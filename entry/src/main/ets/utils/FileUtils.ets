import fs from '@ohos.file.fs';
import { common } from '@kit.AbilityKit';
import { Logger } from './Logger';
import { EncodingDetector } from './EncodingDetector';

/**
 * 文件工具：读写、复制、目录管理、书名处理
 */
export class FileUtils {
  private static readonly TAG = 'FileUtils';

  // ========== 目录与路径 ==========

  /**
   * 获取应用沙盒 books 目录的绝对路径，不存在则创建
   */
  static ensureBooksDir(ctx: common.UIAbilityContext): string {
    const dir = `${ctx.filesDir}/books`;
    if (!fs.accessSync(dir)) {
      fs.mkdirSync(dir, true);
    }
    return dir;
  }

  // ========== 读写 ==========

  /**
   * 通过 URI 读取文件全部字节
   */
  static readBytesFromUri(uri: string): Uint8Array {
    const file = fs.openSync(uri, fs.OpenMode.READ_ONLY);
    try {
      const stat = fs.statSync(file.fd);
      const buf = new ArrayBuffer(stat.size);
      fs.readSync(file.fd, buf);
      return new Uint8Array(buf);
    } finally {
      fs.closeSync(file);
    }
  }

  /**
   * 通过文件路径读取全部字节
   */
  static async readBytesFromPath(filePath: string): Promise<Uint8Array> {
    const file: fs.File = await fs.open(filePath, fs.OpenMode.READ_ONLY);
    try {
      const stat: fs.Stat = await fs.stat(file.fd);
      const buf: ArrayBuffer = new ArrayBuffer(stat.size);
      await fs.read(file.fd, buf);
      return new Uint8Array(buf);
    } finally {
      await fs.close(file);
    }
  }

  /**
   * 写入字节到指定路径
   */
  static writeBytes(filePath: string, bytes: Uint8Array): void {
    const file = fs.openSync(filePath, fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC);
    try {
      fs.writeSync(file.fd, bytes.buffer);
    } finally {
      fs.closeSync(file);
    }
  }

  /**
   * 读取文件全部文本（按指定编码解码）
   */
  static async readText(filePath: string, encoding: string): Promise<string> {
    const bytes: Uint8Array = await FileUtils.readBytesFromPath(filePath);
    return EncodingDetector.decode(bytes, encoding);
  }

  /**
   * 删除文件
   */
  static deleteFile(filePath: string): boolean {
    try {
      if (fs.accessSync(filePath)) {
        fs.unlinkSync(filePath);
        return true;
      }
      return false;
    } catch (e) {
      Logger.error(FileUtils.TAG, 'deleteFile failed: %{public}s', JSON.stringify(e));
      return false;
    }
  }

  // ========== 书名与封面色 ==========

  /**
   * 从 URI 中提取文件名（不含扩展名）
   */
  static extractFileNameFromUri(uri: string): string {
    try {
      const decoded = decodeURIComponent(uri);
      const lastSlash = decoded.lastIndexOf('/');
      const fullName = lastSlash >= 0 ? decoded.substring(lastSlash + 1) : decoded;
      const dotIdx = fullName.lastIndexOf('.');
      return dotIdx > 0 ? fullName.substring(0, dotIdx) : fullName;
    } catch (e) {
      return '未知书名';
    }
  }

  /**
   * 清理书名：去除常见后缀如 "-全本"、"（精校版）" 等
   */
  static sanitizeTitle(name: string): string {
    let t = name.trim();
    t = t.replace(/\s*[\[(【][^\]）】]*[\])】]\s*/g, '');
    t = t.replace(/\s*[Bb]y\s+.+$/g, '');
    t = t.replace(/\s*作者[:：].+$/g, '');
    return t.length > 0 ? t : '未知书名';
  }

  /**
   * 根据书名生成稳定的封面色
   */
  static generateCoverColor(title: string): string {
    if (!title || title.length === 0) {
      return '#FFB084';
    }
    let hash = 0;
    for (let i = 0; i < title.length; i++) {
      hash = (hash * 31 + title.charCodeAt(i)) & 0xFFFFFFFF;
    }
    const palette = [
      '#FF6B35', '#FFB084', '#F5A623', '#7BDCB5',
      '#50C9C3', '#4A90E2', '#96C055', '#D0021B',
      '#BD10E0', '#9013FE'
    ];
    const idx = Math.abs(hash) % palette.length;
    return palette[idx];
  }
}
