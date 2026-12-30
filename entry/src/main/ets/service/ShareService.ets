import { common } from '@kit.AbilityKit';
import { systemShare } from '@kit.ShareKit';
import { uniformTypeDescriptor as utd } from '@kit.ArkData';
import fs from '@ohos.file.fs';
import fileUri from '@ohos.file.fileuri';
import { BookInfo } from '../model/BookInfo';
import { Logger } from '../utils/Logger';

/**
 * 分享服务（出站）— 使用官方 Share Kit
 *
 * 实现规范（来自华为官方文档）：
 * 1. 构造函数 systemShare.SharedData({ utd, uri, title }) 的"首条记录"决定了分享面板的展示类型
 *    - 首条是 PLAIN_TEXT → 系统按"分享文本"处理，目标应用只能拿到文字
 *    - 首条是 TEXT + uri → 系统按"分享 txt 文件"处理，目标应用拿到真实文件
 * 2. 多文件分享：构造函数放首条文件 URI，addRecord 追加其他文件 URI
 * 3. 文件 URI 用 fileUri.getUriFromPath 转换（保证跨应用可访问）
 * 4. 沙盒 filesDir 文件不能直接分享，必须先复制到 cacheDir
 *
 * 关键修复：早期版本把 PLAIN_TEXT（书名摘要）作为首条记录，导致系统按"分享文本"处理，
 * 目标应用只能拿到一段文字，而不是 txt 文件本身。现在改为始终以 TEXT + uri 作为首条记录。
 */
export class ShareService {
  private static TAG = 'ShareService';
  private static sharing: boolean = false;

  /**
   * 分享单本书
   * @returns true 表示已拉起分享面板，false 表示失败
   */
  static async shareBook(ctx: common.UIAbilityContext, book: BookInfo): Promise<boolean> {
    try {
      const srcPath = `${ctx.filesDir}/${book.filePath}`;
      if (!(await fs.access(srcPath))) {
        Logger.error(ShareService.TAG, 'source file not found: %{public}s', srcPath);
        return false;
      }
      const fileUriStr: string = await ShareService.copyToCacheAndGetUri(ctx, book.title, srcPath);
      if (!fileUriStr) {
        return false;
      }
      // 关键：构造函数直接用 TEXT + uri 作为首条记录，系统才会按"分享 txt 文件"处理
      // 早期版本这里用 PLAIN_TEXT 文本摘要作为首条记录，导致目标应用只拿到文字"《xxx》"
      const shareData = new systemShare.SharedData({
        utd: utd.UniformDataType.TEXT,
        title: `${book.title}.txt`,
        uri: fileUriStr
      });
      Logger.info(ShareService.TAG, 'share single, title=%{public}s, uri=%{public}s', book.title, fileUriStr);
      await ShareService.showSharePanel(ctx, shareData, systemShare.SelectionMode.SINGLE);
      return true;
    } catch (e) {
      Logger.error(ShareService.TAG, 'shareBook failed: %{public}s', JSON.stringify(e));
      return false;
    }
  }

  /**
   * 批量分享多本书
   * 构造函数放第一本书的文件 URI，其他书用 addRecord 追加
   */
  static async shareBooks(ctx: common.UIAbilityContext, books: BookInfo[]): Promise<void> {
    // 异步准备期间避免重复点击同时写入同名缓存文件。
    if (!books || books.length === 0 || ShareService.sharing) return;
    ShareService.sharing = true;
    try {
      await ShareService.shareSelectedBooks(ctx, books);
    } finally {
      ShareService.sharing = false;
    }
  }

  private static async shareSelectedBooks(ctx: common.UIAbilityContext, books: BookInfo[]): Promise<void> {
    if (books.length === 1) {
      await ShareService.shareBook(ctx, books[0]);
      return;
    }

    // 先收集所有可分享的文件 URI
    const fileUris: string[] = [];
    const titles: string[] = [];
    for (const book of books) {
      try {
        const srcPath = `${ctx.filesDir}/${book.filePath}`;
        if (!(await fs.access(srcPath))) {
          Logger.warn(ShareService.TAG, 'skip (file not found): %{public}s', book.title);
          continue;
        }
        const fileUriStr: string = await ShareService.copyToCacheAndGetUri(ctx, book.title, srcPath);
        if (!fileUriStr) continue;
        fileUris.push(fileUriStr);
        titles.push(book.title);
      } catch (e) {
        Logger.warn(ShareService.TAG, 'skip book %{public}s: %{public}s', book.title, JSON.stringify(e));
      }
    }
    if (fileUris.length === 0) {
      Logger.warn(ShareService.TAG, 'no valid files to share');
      return;
    }
    Logger.info(ShareService.TAG, 'share multiple, count=%{public}d', fileUris.length);

    // 单本有效文件时退化为单本分享
    if (fileUris.length === 1) {
      const shareData = new systemShare.SharedData({
        utd: utd.UniformDataType.TEXT,
        title: `${titles[0]}.txt`,
        uri: fileUris[0]
      });
      await ShareService.showSharePanel(ctx, shareData, systemShare.SelectionMode.SINGLE);
      return;
    }

    // 多本：构造函数用首条文件 URI，addRecord 追加其他文件 URI
    // 注意：所有记录都必须是 TEXT + uri 类型，不能夹杂 PLAIN_TEXT（否则面板会混乱）
    const shareData = new systemShare.SharedData({
      utd: utd.UniformDataType.TEXT,
      title: `${titles[0]}.txt`,
      uri: fileUris[0]
    });
    for (let i = 1; i < fileUris.length; i++) {
      shareData.addRecord({
        utd: utd.UniformDataType.TEXT,
        title: `${titles[i]}.txt`,
        uri: fileUris[i]
      });
    }
    await ShareService.showSharePanel(ctx, shareData, systemShare.SelectionMode.BATCH);
  }

  /**
   * 拉起系统分享面板
   */
  private static showSharePanel(ctx: common.UIAbilityContext,
    shareData: systemShare.SharedData,
    selectionMode: systemShare.SelectionMode): Promise<void> {
    return new Promise<void>((resolve: () => void, reject: (e: Object) => void): void => {
      try {
        const controller = new systemShare.ShareController(shareData);
        controller.on('dismiss', () => {
          Logger.info(ShareService.TAG, 'share panel closed');
          resolve();
        });
        controller.show(ctx, {
          previewMode: systemShare.SharePreviewMode.DETAIL,
          selectionMode: selectionMode
        }).then(resolve).catch((e: Object) => {
          Logger.error(ShareService.TAG, 'show failed: %{public}s', JSON.stringify(e));
          reject(e);
        });
      } catch (e) {
        Logger.error(ShareService.TAG, 'showSharePanel exception: %{public}s', JSON.stringify(e));
        reject(e);
      }
    });
  }

  /**
   * 把沙盒文件复制到 cacheDir 并转换为跨应用可访问的 URI
   *
   * 为什么要复制：
   * - 沙盒 filesDir 下的文件其他应用没有读取权限
   * - cacheDir 是应用临时缓存目录，复制后通过 fileUri.getUriFromPath 转换
   *   可被系统分享面板/目标应用读取
   * - 分享完成后系统会自动清理临时文件
   *
   * @returns file:// URI 字符串，失败返回空字符串
   */
  private static async copyToCacheAndGetUri(ctx: common.UIAbilityContext,
    title: string, srcPath: string): Promise<string> {
    try {
      const safeTitle = ShareService.sanitizeFileName(title);
      const tempName = `${safeTitle}.txt`;
      const tempPath = `${ctx.cacheDir}/${tempName}`;
      // 同名文件先删除（重复分享场景）
      try {
        if (await fs.access(tempPath)) {
          await fs.unlink(tempPath);
        }
      } catch (e) { /* 忽略 */ }
      await fs.copyFile(srcPath, tempPath);
      // 用 @ohos.file.fileuri 模块转换，得到跨应用可访问的 file:// URI
      return fileUri.getUriFromPath(tempPath);
    } catch (e) {
      Logger.error(ShareService.TAG, 'copyToCacheAndGetUri failed: %{public}s', JSON.stringify(e));
      return '';
    }
  }

  /**
   * 文件名净化：去除 Windows/Linux 不允许的字符
   */
  private static sanitizeFileName(name: string): string {
    const cleaned = (name ?? '').replace(/[\\/:*?"<>|]/g, '_').trim();
    return cleaned.length > 0 ? cleaned : 'book';
  }
}
