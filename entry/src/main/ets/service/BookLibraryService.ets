import { BookInfo } from '../model/BookInfo';
import { PreferencesService } from './PreferencesService';
import { ChapterInfo } from '../model/ChapterInfo';
import { ChapterParserService } from './ChapterParserService';
import { FileUtils } from '../utils/FileUtils';
import { common } from '@kit.AbilityKit';
import { Logger } from '../utils/Logger';
import dataPreferences from '@ohos.data.preferences';

/**
 * 书库管理服务：CRUD + 章节缓存
 */
export class BookLibraryService {
  private static readonly TAG = 'BookLibraryService';
  private static readonly CHAPTERS_STORE = 'zhixin_chapters';

  /**
   * 获取全部书库书目
   */
  static async listAll(): Promise<BookInfo[]> {
    return await PreferencesService.getInstance().getAllBooks();
  }

  /**
   * 按 id 获取单本书（避免读取整个书库）
   */
  static async getBookById(bookId: string): Promise<BookInfo | null> {
    const books = await BookLibraryService.listAll();
    return books.find((b: BookInfo): boolean => b.id === bookId) ?? null;
  }

  /**
   * 读取缓存的章节列表（带文件大小校验，避免文件变更后用旧缓存）
   * 返回 null 表示无缓存或缓存失效
   */
  static async getCachedChapters(ctx: common.UIAbilityContext, book: BookInfo): Promise<ChapterInfo[] | null> {
    try {
      const prefs = await dataPreferences.getPreferences(ctx, BookLibraryService.CHAPTERS_STORE);
      const raw = await prefs.get(`${book.id}_${book.fileSize}`, '');
      if (!raw || (raw as string).length === 0) return null;
      const chapters = JSON.parse(raw as string) as ChapterInfo[];
      if (!Array.isArray(chapters) || chapters.length === 0) return null;
      return chapters;
    } catch (e) {
      return null;
    }
  }

  /**
   * 保存章节列表到缓存（以 bookId_fileSize 为 key，文件大小变化时自动失效）
   */
  static async saveCachedChapters(ctx: common.UIAbilityContext, book: BookInfo, chapters: ChapterInfo[]): Promise<void> {
    try {
      const prefs = await dataPreferences.getPreferences(ctx, BookLibraryService.CHAPTERS_STORE);
      await prefs.put(`${book.id}_${book.fileSize}`, JSON.stringify(chapters));
      await prefs.flush();
    } catch (e) {
      Logger.warn(BookLibraryService.TAG, 'saveCachedChapters failed: %{public}s', JSON.stringify(e));
    }
  }

  /**
   * 添加新书
   */
  static async add(book: BookInfo): Promise<void> {
    const books = await BookLibraryService.listAll();
    books.push(book);
    await PreferencesService.getInstance().saveAllBooks(books);
  }

  /**
   * 更新书本信息
   */
  static async update(book: BookInfo): Promise<void> {
    const books = await BookLibraryService.listAll();
    const idx = books.findIndex(b => b.id === book.id);
    if (idx >= 0) {
      books[idx] = book;
      await PreferencesService.getInstance().saveAllBooks(books);
    }
  }

  /**
   * 删除单本书（同时删除沙盒文件）
   */
  static async remove(ctx: common.UIAbilityContext, bookId: string): Promise<void> {
    const books = await BookLibraryService.listAll();
    const idx = books.findIndex(b => b.id === bookId);
    if (idx < 0) return;
    const book = books[idx];
    // 删除沙盒文件
    const absPath = `${ctx.filesDir}/${book.filePath}`;
    FileUtils.deleteFile(absPath);
    books.splice(idx, 1);
    await PreferencesService.getInstance().saveAllBooks(books);
  }

  /**
   * 批量删除
   */
  static async removeBatch(ctx: common.UIAbilityContext, ids: string[]): Promise<void> {
    for (const id of ids) {
      await BookLibraryService.remove(ctx, id);
    }
  }

  /**
   * 加入/移出书架
   */
  static async toggleShelf(bookId: string): Promise<BookInfo | null> {
    const books = await BookLibraryService.listAll();
    const idx = books.findIndex(b => b.id === bookId);
    if (idx < 0) return null;
    books[idx].inShelf = !books[idx].inShelf;
    await PreferencesService.getInstance().saveAllBooks(books);
    return books[idx];
  }

  /**
   * 批量加入书架
   */
  static async addToShelfBatch(ids: string[]): Promise<void> {
    const books = await BookLibraryService.listAll();
    for (const b of books) {
      if (ids.includes(b.id)) {
        b.inShelf = true;
      }
    }
    await PreferencesService.getInstance().saveAllBooks(books);
  }

  /**
   * 移到分组
   */
  static async moveToGroup(ids: string[], groupId: string | undefined): Promise<void> {
    const books = await BookLibraryService.listAll();
    for (const b of books) {
      if (ids.includes(b.id)) {
        b.groupId = groupId;
        b.inShelf = true; // 移到分组自动加入书架
      }
    }
    await PreferencesService.getInstance().saveAllBooks(books);
  }

  /**
   * 更新最近阅读时间
   */
  static async touchReadTime(bookId: string): Promise<void> {
    const books = await BookLibraryService.listAll();
    const idx = books.findIndex(b => b.id === bookId);
    if (idx >= 0) {
      books[idx].lastReadTime = Date.now();
      await PreferencesService.getInstance().saveAllBooks(books);
    }
  }

  // ========== 章节加载 ==========

  /**
   * 解析书本章节列表
   * 注意：每次调用都会重新解析，建议 UI 缓存
   */
  static async parseChapters(ctx: common.UIAbilityContext, book: BookInfo): Promise<ChapterInfo[]> {
    try {
      const absPath = `${ctx.filesDir}/${book.filePath}`;
      const content: string = await FileUtils.readText(absPath, book.encoding);
      return ChapterParserService.parse(content);
    } catch (e) {
      Logger.error(BookLibraryService.TAG, 'parseChapters failed: %{public}s', JSON.stringify(e));
      return [];
    }
  }
}
