import { common, Want } from '@kit.AbilityKit';
import { systemShare } from '@kit.ShareKit';
import util from '@ohos.util';
import { promptAction } from '@kit.ArkUI';
import { Logger } from '../utils/Logger';
import { ChapterInfo } from '../model/ChapterInfo';
import { FileUtils } from '../utils/FileUtils';
import { BookLibraryService } from './BookLibraryService';
import { FileImportService } from './FileImportService';
import { BookInfo, computeFingerprint } from '../model/BookInfo';
import { ContinueService } from './ContinueService';

/**
 * 分享接收服务（入站）
 *
 * 实现说明：
 * 1. onCreate 场景（应用未启动）：want.parameters 中无直接数据，必须用
 *    systemShare.getSharedData(want) 提取 SharedData，再遍历 records
 * 2. onNewWant 场景（应用已运行）：系统会直接把文件 URI 放入 want.parameters
 *    的 'ability.params.stream' 字段（数组），可直接读取，无需 getSharedData
 * 3. 双通道兜底：先尝试 'ability.params.stream'，再 fallback 到 getSharedData
 *
 * 去重：复用 FileImportService.importBatch 的 fingerprint 去重逻辑，
 * 同一本书（fingerprint 相同）不会重复添加，并显示精确提示（新增/已存在）。
 */
export class ShareReceiveService {
  static readonly TAG = 'ShareReceiveService';
  // 系统分享文件 URI 在 want.parameters 中的标准 key
  private static readonly KEY_STREAM = 'ability.params.stream';

  static handleWant(ctx: common.UIAbilityContext, want: Want): void {
    if (!want) {
      return;
    }
    const action = want.action ?? '';
    const params = (want.parameters ?? {}) as Record<string, Object>;
    // 打印完整 want 信息便于调试（文件管理器/系统分享面板的 want 结构差异较大）
    Logger.info(ShareReceiveService.TAG, 'handleWant action=%{public}s, uri=%{public}s, params keys=%{public}s',
      action, want.uri ?? 'null', JSON.stringify(Object.keys(params)));

    // 1. 跨设备流转恢复（应用接续）：want.parameters 含 bookId
    const bookId = params['bookId'] as string;
    if (bookId && bookId.length > 0) {
      Logger.info(ShareReceiveService.TAG, 'continuation restore, bookId=%{public}s', bookId);
      ContinueService.restoreFromWant(ctx, want);
      try {
        ctx.eventHub.emit('continueRestore', want);
      } catch (e) {
        // 忽略
      }
      return;
    }

    // 2. 系统分享接收：先从 want.parameters 读 ability.params.stream
    //    （onNewWant 场景系统直接放 stream；部分 onCreate 场景也会有）
    const streamUris = ShareReceiveService.extractStreamUris(params);
    if (streamUris.length > 0) {
      Logger.info(ShareReceiveService.TAG, 'found stream uris in want.parameters, count=%{public}d',
        streamUris.length);
      ShareReceiveService.importUris(ctx, streamUris);
      return;
    }

    // 3. want.uri 直接是文件 URI（部分文件管理器"打开方式"场景）
    //    这种场景下 want.action 通常是 'ohos.want.action.viewData' 或 'ohos.want.action.sendData'
    if (want.uri && want.uri.startsWith('file://')) {
      Logger.info(ShareReceiveService.TAG, 'found file uri in want.uri: %{public}s', want.uri);
      ShareReceiveService.importUris(ctx, [want.uri]);
      return;
    }

    // 4. fallback：getSharedData（onCreate 场景 stream 未直接传递）
    //    只要 action 是 sendData 或 viewData 都尝试一次 getSharedData
    if (action === 'ohos.want.action.sendData' || action === 'ohos.want.action.viewData') {
      ShareReceiveService.handleSharedData(ctx, want);
    }
  }

  /**
   * 从 want.parameters 中提取 'ability.params.stream' 数组
   * 该字段可能是 string[] 或单个 string
   */
  private static extractStreamUris(params: Record<string, Object>): string[] {
    const result: string[] = [];
    const raw = params[ShareReceiveService.KEY_STREAM];
    if (!raw) {
      return result;
    }
    if (Array.isArray(raw)) {
      for (const item of raw as Object[]) {
        const s = ShareReceiveService.uriToString(item);
        if (s) result.push(s);
      }
    } else {
      const s = ShareReceiveService.uriToString(raw);
      if (s) result.push(s);
    }
    return result;
  }

  /**
   * 把 stream 元素（可能是 string 或 {toString():string}）统一转 string
   */
  private static uriToString(v: Object): string {
    if (!v) return '';
    if (typeof v === 'string') return v as string;
    try {
      return String(v);
    } catch (e) {
      return '';
    }
  }

  /**
   * 用 systemShare.getSharedData 提取分享数据并导入书库
   * （onCreate 场景兜底通道）
   */
  private static handleSharedData(ctx: common.UIAbilityContext, want: Want): void {
    systemShare.getSharedData(want)
      .then((data: systemShare.SharedData) => {
        if (!data) {
          Logger.warn(ShareReceiveService.TAG, 'getSharedData returned null');
          return;
        }
        const records = data.getRecords();
        if (!records || records.length === 0) {
          Logger.warn(ShareReceiveService.TAG, 'no shared records');
          return;
        }
        Logger.info(ShareReceiveService.TAG, 'shared records count=%{public}d', records.length);
        ShareReceiveService.processRecords(ctx, records);
      })
      .catch((e: Object) => {
        Logger.error(ShareReceiveService.TAG, 'getSharedData failed: %{public}s', JSON.stringify(e));
      });
  }

  /**
   * 遍历分享记录，按 utd 分类处理：
   * - 文件记录（有 uri）→ 读 txt 文件导入书库
   * - 纯文本记录（有 content）→ 尝试解析为应用内 JSON 协议，否则忽略
   */
  private static async processRecords(ctx: common.UIAbilityContext,
    records: systemShare.SharedRecord[]): Promise<void> {
    const uris: string[] = [];
    for (const record of records) {
      try {
        const utdValue: string = record.utd;
        const uri: string | undefined = record.uri;
        const content: string | undefined = record.content;
        Logger.info(ShareReceiveService.TAG, 'record utd=%{public}s, hasUri=%{public}s, hasContent=%{public}s',
          utdValue, uri ? 'true' : 'false', content ? 'true' : 'false');

        if (uri && uri.length > 0) {
          uris.push(uri);
          continue;
        }
        // 纯文本记录：尝试解析为应用内 JSON 协议（碰一碰/应用内分享）
        if (content && content.length > 0) {
          if (content.trim().startsWith('{') && content.indexOf('zhixin_reader') >= 0) {
            await ShareReceiveService.importSharedBook(ctx, content);
          }
        }
      } catch (e) {
        Logger.error(ShareReceiveService.TAG, 'process record failed: %{public}s', JSON.stringify(e));
      }
    }
    if (uris.length > 0) {
      await ShareReceiveService.importUris(ctx, uris);
    }
  }

  /**
   * 批量导入 URI 文件到书库
   *
   * 复用 FileImportService.importBatch 的去重逻辑：
   * - 同一本书（fingerprint 相同）不会重复添加
   * - 根据新导入 / 已存在数量显示精确提示
   */
  private static async importUris(ctx: common.UIAbilityContext, uris: string[]): Promise<void> {
    try {
      const result = await FileImportService.importBatch(ctx, uris);
      Logger.info(ShareReceiveService.TAG,
        'shared import done, imported=%{public}d, duplicates=%{public}d',
        result.imported.length, result.duplicates.length);

      // 显示精确提示（区分新增 / 已存在 / 全部失败）
      if (result.imported.length === 0 && result.duplicates.length === 0) {
        promptAction.showToast({ message: '导入失败' });
      } else if (result.imported.length === 0) {
        promptAction.showToast({
          message: result.duplicates.length === 1
            ? '书库中已有此书'
            : `书库中已有这 ${result.duplicates.length} 本书`
        });
      } else if (result.duplicates.length === 0) {
        promptAction.showToast({
          message: result.imported.length === 1
            ? '已添加到书库'
            : `已添加 ${result.imported.length} 本书到书库`
        });
      } else {
        promptAction.showToast({
          message: `新增 ${result.imported.length} 本，${result.duplicates.length} 本已存在`
        });
      }

      // 有新书或重复书都触发刷新（重复场景虽没新增，但用户可能想看到现有书的位置）
      if (result.imported.length > 0 || result.duplicates.length > 0) {
        try {
          ctx.eventHub.emit('shareReceived', null);
        } catch (e) { /* 忽略 */ }
      }
    } catch (e) {
      Logger.error(ShareReceiveService.TAG, 'importUris failed: %{public}s', JSON.stringify(e));
      promptAction.showToast({ message: '导入失败' });
    }
  }

  /**
   * 解析应用内分享 JSON 协议并导入书库
   * 协议：{app:'zhixin_reader', title, author, content}
   *
   * 去重：基于 fingerprint 检查书库，已存在则跳过并提示
   */
  private static async importSharedBook(ctx: common.UIAbilityContext, raw: string): Promise<void> {
    try {
      const payload = JSON.parse(raw) as Record<string, Object>;
      const app = payload['app'] as string;
      if (app !== 'zhixin_reader') {
        Logger.warn(ShareReceiveService.TAG, 'not a zhixin book payload');
        return;
      }
      const title = (payload['title'] as string) ?? '分享小说';
      const author = (payload['author'] as string) ?? '未知作者';
      const content = (payload['content'] as string) ?? '';
      if (content.length === 0) {
        Logger.warn(ShareReceiveService.TAG, 'empty content in payload');
        return;
      }

      // 去重检查：基于 title + charCount 计算 fingerprint，在书库查找
      const fingerprint = computeFingerprint(title, content.length);
      const allBooks = await BookLibraryService.listAll();
      const existing = allBooks.find((b: BookInfo): boolean => (b.fingerprint ?? '') === fingerprint);
      if (existing) {
        Logger.info(ShareReceiveService.TAG,
          'shared book already imported, skip: title=%{public}s, fp=%{public}s', title, fingerprint);
        promptAction.showToast({ message: '书库中已有此书' });
        try {
          ctx.eventHub.emit('shareReceived', null);
        } catch (e) { /* 忽略 */ }
        return;
      }

      const bookId = `share_${Date.now()}`;
      const dir = FileUtils.ensureBooksDir(ctx);
      const absPath = `${dir}/${bookId}.txt`;
      const encoder = new util.TextEncoder();
      const bytes: Uint8Array = encoder.encode(content);
      FileUtils.writeBytes(absPath, bytes);

      const tempBook: BookInfo = {
        id: bookId,
        title: title,
        author: author,
        filePath: `books/${bookId}.txt`,
        fileSize: bytes.length,
        encoding: 'UTF-8',
        charCount: content.length,
        chapterCount: 0,
        importTime: Date.now(),
        lastReadTime: 0,
        coverColor: FileUtils.generateCoverColor(title),
        inShelf: false,
        fingerprint: fingerprint
      };
      const chapters: ChapterInfo[] = await BookLibraryService.parseChapters(ctx, tempBook);
      tempBook.chapterCount = chapters.length;
      await BookLibraryService.add(tempBook);
      Logger.info(ShareReceiveService.TAG, 'shared book imported: %{public}s', title);
      promptAction.showToast({ message: '已添加到书库' });
      try {
        ctx.eventHub.emit('shareReceived', null);
      } catch (e) { /* 忽略 */ }
    } catch (e) {
      Logger.error(ShareReceiveService.TAG, 'importSharedBook failed: %{public}s', JSON.stringify(e));
    }
  }
}
