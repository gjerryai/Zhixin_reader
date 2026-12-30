import { harmonyShare, systemShare } from '@kit.ShareKit';
import { uniformTypeDescriptor as utd } from '@kit.ArkData';
import { common } from '@kit.AbilityKit';
import { BookLibraryService } from './BookLibraryService';
import { BookInfo } from '../model/BookInfo';
import { FileUtils } from '../utils/FileUtils';
import { Logger } from '../utils/Logger';

/**
 * 碰一碰分享服务
 *
 * 基于 @kit.ShareKit 的 harmonyShare + systemShare 实现。
 * - startListening：ReaderPage 进入时注册 knockShare 监听
 * - stopListening：ReaderPage 退出时注销
 * - 碰一碰触发时构建 SharedData（PLAIN_TEXT + JSON），调用 target.share()
 */
export class KnockShareService {
  private static TAG = 'KnockShareService';
  private static supported: boolean = false;
  private static checked: boolean = false;

  /**
   * 是否支持碰一碰分享
   * 通过一次性注册+注销探测能力（harmonyShare 是 namespace 不能作为对象判断）
   */
  static isSupported(): boolean {
    if (KnockShareService.checked) {
      return KnockShareService.supported;
    }
    KnockShareService.checked = true;
    try {
      const dummy = (target: harmonyShare.SharableTarget): void => {};
      harmonyShare.on('knockShare', dummy);
      harmonyShare.off('knockShare');
      KnockShareService.supported = true;
    } catch (e) {
      KnockShareService.supported = false;
    }
    return KnockShareService.supported;
  }

  /**
   * 注册碰一碰监听（ReaderPage aboutToAppear 时调用）
   */
  static startListening(bookId: string): void {
    if (!KnockShareService.isSupported()) {
      Logger.warn(KnockShareService.TAG, 'HarmonyShare not supported');
      return;
    }
    try {
      harmonyShare.on('knockShare', (target: harmonyShare.SharableTarget) => {
        KnockShareService.onKnockTriggered(target, bookId);
      });
      Logger.info(KnockShareService.TAG, 'knockShare listener registered');
    } catch (e) {
      Logger.error(KnockShareService.TAG, 'register failed: %{public}s', JSON.stringify(e));
    }
  }

  /**
   * 注销监听（ReaderPage aboutToDisappear 时调用）
   */
  static stopListening(): void {
    if (!KnockShareService.isSupported()) {
      return;
    }
    try {
      harmonyShare.off('knockShare');
      Logger.info(KnockShareService.TAG, 'knockShare listener unregistered');
    } catch (e) {
      Logger.error(KnockShareService.TAG, 'unregister failed: %{public}s', JSON.stringify(e));
    }
  }

  /**
   * 碰一碰触发回调：构建分享数据并发送
   */
  private static async onKnockTriggered(
    target: harmonyShare.SharableTarget, bookId: string
  ): Promise<void> {
    try {
      const ctx = getContext() as common.UIAbilityContext;
      const allBooks = await BookLibraryService.listAll();
      const book = allBooks.find((b: BookInfo): boolean => b.id === bookId);
      if (!book) {
        try {
          await target.reject(harmonyShare.SharableErrorCode.NO_CONTENT_ERROR);
        } catch (e2) {
          // 忽略
        }
        return;
      }

      // 读取整本小说文本
      const absPath = `${ctx.filesDir}/${book.filePath}`;
      const content: string = await FileUtils.readText(absPath, book.encoding);

      // 构建 JSON 内容（含书名、作者、正文）
      const payload: Record<string, string> = {
        'app': 'zhixin_reader',
        'title': book.title,
        'author': book.author,
        'content': content
      };
      const jsonContent = JSON.stringify(payload);

      const shareData: systemShare.SharedData = new systemShare.SharedData({
        utd: utd.UniformDataType.PLAIN_TEXT,
        content: jsonContent,
        title: book.title,
        description: `${book.author} · ${book.chapterCount} 章`
      });

      await target.share(shareData);
      Logger.info(KnockShareService.TAG, 'share sent, title=%{public}s', book.title);
    } catch (e) {
      Logger.error(KnockShareService.TAG, 'share failed: %{public}s', JSON.stringify(e));
      try {
        await target.reject(harmonyShare.SharableErrorCode.NO_CONTENT_ERROR);
      } catch (e2) {
        // 忽略
      }
    }
  }
}
