import { router, promptAction, display, window, MeasureText } from '@kit.ArkUI';
import { common, ConfigurationConstant } from '@kit.AbilityKit';
import { batteryInfo } from '@kit.BasicServicesKit';
import { i18n as I18n } from '@kit.LocalizationKit';
import { BookInfo, createEmptyBook } from '../model/BookInfo';
import { ChapterInfo } from '../model/ChapterInfo';
import { ReaderSettings, FontFamily, getDefaultReaderSettings } from '../model/ReaderSettings';
import { ReadProgress } from '../model/ReadProgress';
import { BookLibraryService } from '../service/BookLibraryService';
import { ChapterParserService } from '../service/ChapterParserService';
import { PreferencesService } from '../service/PreferencesService';
import { KnockShareService } from '../service/KnockShareService';
import { ContinueService } from '../service/ContinueService';
import { TtsService, TtsState } from '../service/TtsService';
import { FileUtils } from '../utils/FileUtils';
import { FlipMode, getThemeColors, BG_THEME_LIST, BgTheme } from '../utils/ThemeUtils';
import { Logger } from '../utils/Logger';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { isChapterTitle, extractChapterTitle } from '../utils/ChapterRegex';
import { SimPageView, SimPage, SimPageItem } from '../components/SimPageView';

// 每次打开书籍时一次性确定章节列表，阅读期间无需发送数据变更通知。
class ChapterDataSource implements IDataSource {
  private chapters: ChapterInfo[];

  constructor(chapters: ChapterInfo[]) {
    this.chapters = chapters;
  }

  totalCount(): number {
    return this.chapters.length;
  }

  getData(index: number): ChapterInfo {
    return this.chapters[index];
  }

  registerDataChangeListener(_listener: DataChangeListener): void {}
  unregisterDataChangeListener(_listener: DataChangeListener): void {}
}

/**
 * 仿真翻页单页数据结构（从 SimPageView 导入，便于 ReaderPage 直接使用）
 * - chapterIndex: 所属章节
 * - pageIndex: 该章内的页码（0-based）
 * - isChapterStart: 是否是章节首页（用于显示章节标题）
 * - title: 章节标题（首页显示）
 * - items: 该页的段落片段数组（带段落索引，用于 TTS 高亮）
 */

/**
 * 阅读器主页
 *
 * 功能：
 * - 瀑布流模式：所有章节拼接为长 List，可一直往下翻，自动显示下一章
 * - 仿真模式：按屏幕高度自动分页，Swiper 左右翻页带书本动画，点击右侧下一页
 * - 点击分区（瀑布流）：上/中/下 三分屏（点上方看前面/点下方看后面/呼出工具栏）
 * - 点击分区（仿真）：左/中/右 三分屏（上一页/呼出/下一页）
 * - 工具栏呼出后再次点击中间可隐藏
 * - 工具栏：上一章/下一章 + 目录/夜间/设置
 * - 目录从底部向上划出卡片
 * - 设置面板从底部向上划出（亮度/字号/字体/背景/翻页/间距）
 * - 顶部/底部/工具栏背景色统一跟随阅读主题
 * - 正文段首空两格，章节标题加大，过滤连续重复的章节名
 * - 全文缓存：一次性读取文件，章节内容用 substring 取，避免重复 IO
 * - 阅读时长统计：进入阅读器开始计时，每分钟累计一次
 */
@Entry
@Component
struct ReaderPage {
  @State book: BookInfo = createEmptyBook();
  @State chapters: ChapterInfo[] = [];
  @State currentChapterIndex: number = 0;
  @State settings: ReaderSettings = getDefaultReaderSettings();
  @State showToolbar: boolean = false;
  @State showChapterSheet: boolean = false;
  @State showSettingsSheet: boolean = false;
  @State isLoading: boolean = true;
  @State loadError: string = '';
  @State currentTime: string = '';
  @State batteryLevel: number = 100;
  @State searchChapterText: string = '';
  @State filteredChapters: ChapterInfo[] = [];

  private ctx: common.UIAbilityContext = getContext(this) as common.UIAbilityContext;
  private chapterSource: ChapterDataSource = new ChapterDataSource([]);
  private disposed: boolean = false;
  private listScroller: ListScroller = new ListScroller();
  private swiperController: SwiperController = new SwiperController();
  private timerId: number = -1;
  private pendingTimerId: number = -1;
  private win: window.Window | null = null;
  // 底部导航条高度（来自 EntryAbility），用于工具栏避让
  @StorageProp('navigationBarHeight') navBarHeight: number = 0;
  // 系统状态栏高度（来自 EntryAbility），用于顶栏避让
  @StorageProp('statusBarHeight') statusBarHeight: number = 36;
  // 内容区可用高度（通过onAreaChange动态获取，自动适配顶栏/底栏之间的空间）
  // 初始值用屏幕高度估算（减去顶栏约 44vp + 底栏约 56vp），避免首次分页用 600 导致留白
  @State contentAreaHeight: number = Math.max(400, px2vp(display.getDefaultDisplaySync().height) - 100);
  @State contentAreaWidth: number = px2vp(display.getDefaultDisplaySync().width);
  // onAreaChange 是否已首次触发（避免 aboutToAppear 已构建后首次 onAreaChange 又重建一次）
  private areaInitialized: boolean = false;
  // 全文缓存：一次性读取，避免每章重复读文件
  private fullContent: string = '';
  // Bug7: 仿真翻页分页数据 - 所有页面的扁平数组
  @State simPages: SimPage[] = [];
  @State currentSimPageIndex: number = 0;
  // Bug8: 阅读时长统计 - 记录进入阅读器的时间戳
  private readingStartTs: number = 0;
  private readingTimerId: number = -1;
  // 增量加载：已构建分页的章节集合
  private builtChapters: Set<number> = new Set();
  // 增量加载：每章第一页在 simPages 中的索引
  private chapterFirstPageIdx: Map<number, number> = new Map();
  // 章节原始内容缓存（LRU，最多 10 章）
  private chapterRawCache: Map<number, string> = new Map();
  private static readonly CACHE_LIMIT: number = 10;

  // ========== TTS 朗读 ==========
  @State ttsState: TtsState = TtsState.IDLE;
  @State ttsSegmentText: string = '';      // 当前朗读子段文本（控制条预览用）
  private ttsParagraphs: string[] = [];     // 当前朗读章节的段落数组（用于估算段高）
  // 段落实际渲染高度缓存：key = `${chapterIdx}_${paraIdx}`，value = 高度(vp)
  private paraHeightMap: Map<string, number> = new Map();
  @State showTtsBar: boolean = false;
  @State ttsChapterIdx: number = -1;       // 当前朗读的章节索引
  @State ttsParagraphIdx: number = -1;     // 当前朗读段落在章节内的索引（-1 表示未朗读）
  @State ttsParagraphTotal: number = 0;    // 当前章节段落总数
  // 唱片旋转动画
  @State ttsRotateAngle: number = 0;
  private ttsRotating: boolean = false;
  // 用户主动停止标记（区分"自然读完"和"用户关闭"，避免关不掉）
  private ttsUserStopping: boolean = false;
  // TTS 自动翻页跟随标记（区分"TTS 自动翻页"和"用户手动翻页"，避免跳读逻辑误触发形成循环）
  private ttsAutoFlipping: boolean = false;
  // 用户最后查看的页面的第一个段落索引（朗读恢复点）
  private lastViewedChapterIdx: number = -1;
  private lastViewedParagraphIdx: number = -1;
  // SLIDE 模式下当前章节的滚动偏移（vp），用于切换到 SIMULATION 时按比例定位页面
  private slideScrollY: number = 0;
  // 接续启动标记：EntryAbility 检测到接续上下文时直接加载 ReaderPage，
  // 此时路由栈只有一页，返回不能用 router.back()（会退出应用），需 replaceUrl 到 Index
  private isContinueLaunch: boolean = false;
  // 退出标记：退出时清空章节名，避免 pageTransition 退出动画期间闪现章节名
  @State isExiting: boolean = false;
  // 跳过 rebuildSimPagesFromBuilt 中的位置重置（字体/翻页切换时由调用方自己定位）
  // 避免 Swiper 响应两次 currentSimPageIndex 变化（先章节首页再目标页）导致最终停在章节首页
  private skipPositionReset: boolean = false;
  // 自定义背景色选择器
  @State showCustomColorPicker: boolean = false;
  @State customColorR: number = 232;
  @State customColorG: number = 216;
  @State customColorB: number = 184;

  async aboutToAppear() {
    this.disposed = false;
    // 阅读器有自己的夜间模式开关，强制使用浅色模式渲染
    // 避免系统深色模式影响阅读器配色（dark/color.json 里的 reader_bg_* 不会生效）
    try {
      this.ctx.getApplicationContext().setColorMode(ConfigurationConstant.ColorMode.COLOR_MODE_LIGHT);
    } catch (e) { /* 忽略 */ }

    // 超时保护：8 秒后强制解除 isLoading，避免任何 await 卡死导致 splash 图标一直显示
    // （接续场景下 BookLibraryService.getBookById 在新设备上可能因数据库初始化慢而延迟）
    const timeoutId = setTimeout(() => {
      if (this.isLoading) {
        Logger.error('ReaderPage', 'aboutToAppear timeout, force dismiss loading');
        this.loadError = this.loadError.length > 0 ? this.loadError : '加载超时，请重试';
        this.isLoading = false;
      }
    }, 8000);

    try {
      let bookId = '';
      const rawParams = router.getParams();
      if (rawParams) {
        const params = rawParams as Record<string, Object>;
        const id = params['bookId'] as string;
        if (id) {
          bookId = id;
        }
      }

      let continueChapter = 0;
      let isContinue = false;
      let continueFingerprint = '';
      const continueCtx = ContinueService.consumeContext();
      if (continueCtx) {
        bookId = continueCtx.bookId;
        continueChapter = continueCtx.chapterIndex;
        continueFingerprint = continueCtx.fingerprint;
        isContinue = true;
        this.isContinueLaunch = true;
        Logger.info('ReaderPage', 'continue launch, bookId=%{public}s, fp=%{public}s, chapter=%{public}d',
          bookId, continueFingerprint, continueChapter);
      } else {
        Logger.info('ReaderPage', 'normal launch, bookId=%{public}s', bookId);
      }

      if (!bookId || bookId.length === 0) {
        this.loadError = '未指定书本';
        this.isLoading = false;
        clearTimeout(timeoutId);
        return;
      }

      // 接续场景：先用 fingerprint 在本地书库匹配"同一本书"
      // 不同设备 bookId 不同，但同名同字数的书 fingerprint 相同
      // 找到本地匹配书 → 用本地 bookId 加载（覆盖源端 bookId）
      // 找不到 → 接续失败，清 pending 避免循环，提示后回退到主页（不卡在 errorView）
      // 失败时跳到 Index 并切到书架 tab（用户最可能的导入入口）
      if (isContinue && continueCtx) {
        const localBook = await ContinueService.findLocalBookByFingerprint(continueCtx);
        if (localBook) {
          Logger.info('ReaderPage', 'matched local book, srcId=%{public}s, localId=%{public}s',
            bookId, localBook.id);
          bookId = localBook.id; // 切换为本地 bookId，后续加载/进度查询都用它
        } else {
          Logger.warn('ReaderPage', 'no local match, srcFp=%{public}s, srcTitle=%{public}s, srcCc=%{public}s',
            continueFingerprint, continueCtx.sourceTitle, String(continueCtx.sourceCharCount));
          // 清 pending：避免 Index.aboutToAppear 中 peekContext 再次触发跳转 ReaderPage 形成循环
          ContinueService.clearPending();
          // 提示用户接续失败
          try {
            promptAction.showToast({ message: '此设备未找到该书籍，已打开书架' });
          } catch (e) { /* 忽略 */ }
          clearTimeout(timeoutId);
          // 跳到 Index 并切到书架 tab（书架是导入/查看本地书的入口）
          // currentTabIndex=0 → 书架；用 @StorageLink 在 Index 中持久化
          AppStorage.setOrCreate('currentTabIndex', 0);
          setTimeout((): void => {
            router.replaceUrl({ url: 'pages/Index' });
          }, 200);
          return;
        }
      }

      // 并行加载无依赖的资源：设置 / 书本 / 进度（IO 重叠节省时间）
      const settingsP = PreferencesService.getInstance().getReaderSettings()
        .catch((e: Object) => {
          Logger.error('ReaderPage', 'load settings failed: %{public}s', JSON.stringify(e));
          return null;
        });
      const bookP = BookLibraryService.getBookById(bookId)
        .catch((e: Object) => null);
      const progressP = PreferencesService.getInstance().getProgress(bookId)
        .catch((e: Object) => null);

      const results = await Promise.all([settingsP, bookP, progressP]);
      const settings = results[0];
      const found = results[1];
      const progress = results[2];

      if (settings) {
        this.settings = settings;
      }
      if (!found) {
        Logger.warn('ReaderPage', 'book not found, isContinue=%{public}s', String(isContinue));
        this.loadError = isContinue
          ? '此设备上未找到该书籍\n请在此设备上先导入同名同字数的小说'
          : '书本不存在';
        this.isLoading = false;
        clearTimeout(timeoutId);
        return;
      }
      this.book = found;
      // 缓存 BookInfo 到 AppStorage，供跨设备接续 onContinue 同步回调读取
      // （onContinue 不能 await，必须从 AppStorage 同步取 fingerprint）
      ContinueService.saveBookMeta(this.book);

      // 亮度调整 + 状态栏文字颜色设置（不阻塞后续，失败可忽略）
      window.getLastWindow(this.ctx).then((w: window.Window) => {
        this.win = w;
        w.setWindowBrightness(this.settings.brightness).catch(() => {});
        // 状态栏背景色已是透明（EntryAbility 启动时设置），这里只设置文字颜色
        // 夜间模式文字白色，日间模式文字黑色
        const isNight = this.settings.nightMode;
        w.setWindowSystemBarProperties({
          statusBarColor: '#00000000',
          statusBarContentColor: isNight ? '#FFFFFF' : '#000000',
          navigationBarColor: '#00000000',
          navigationBarContentColor: isNight ? '#FFFFFF' : '#000000'
        }).catch(() => {});
      }).catch(() => {});
      // 注：即使 getLastWindow 失败，onPageShow 中 updateSystemBarColor 也会主动获取 win

      // 一次性读取全文并缓存
      try {
        const absPath = `${this.ctx.filesDir}/${this.book.filePath}`;
        const content: string = await FileUtils.readText(absPath, this.book.encoding);
        if (this.disposed || !this.isLoading) {
          clearTimeout(timeoutId);
          return;
        }
        this.fullContent = content;
      } catch (e) {
        this.loadError = '读取文件失败';
        this.isLoading = false;
        clearTimeout(timeoutId);
        return;
      }

      // 优先读章节缓存（跳过全量扫描），读不到才解析并保存缓存
      const cachedChapters = await BookLibraryService.getCachedChapters(this.ctx, this.book);
      if (this.disposed || !this.isLoading) {
        clearTimeout(timeoutId);
        return;
      }
      if (cachedChapters && cachedChapters.length > 0) {
        this.chapters = cachedChapters;
      } else {
        this.chapters = ChapterParserService.parse(this.fullContent);
        if (this.chapters.length > 0) {
          BookLibraryService.saveCachedChapters(this.ctx, this.book, this.chapters);
        }
      }
      this.chapterSource = new ChapterDataSource(this.chapters);
      this.filteredChapters = this.chapters;
      if (this.chapters.length === 0) {
        this.loadError = '无章节内容';
        this.isLoading = false;
        clearTimeout(timeoutId);
        return;
      }

      if (progress) {
        this.currentChapterIndex = isContinue
          ? Math.min(continueChapter, this.chapters.length - 1)
          : Math.min(progress.chapterIndex, this.chapters.length - 1);
      } else {
        this.currentChapterIndex = isContinue
          ? Math.min(continueChapter, this.chapters.length - 1)
          : 0;
      }

      BookLibraryService.touchReadTime(bookId);
      KnockShareService.startListening(bookId);
      ContinueService.saveContext(bookId, this.currentChapterIndex, 0);

      // 启动时间和电量定时器（在构建分页前启动，避免分页耗时影响定时器）
      this.updateTimeBattery();
      this.timerId = setInterval((): void => { this.updateTimeBattery(); }, 10000);

      // 增量加载：仿真模式才需要构建 simPages，瀑布流模式直接用 List 渲染无需分页
      // 关键：先构建分页再设置 isLoading=false，避免 Swiper 短暂空白
      if (this.chapters.length > 0 && this.settings.flipMode === FlipMode.SIMULATION) {
        this.ensureChaptersInWindow(this.currentChapterIndex);
        this.currentSimPageIndex = this.findSimPageIndexByChapter(this.currentChapterIndex);
      }

      // 分页构建完成后再显示阅读器，避免空白 Swiper
      this.isLoading = false;
      clearTimeout(timeoutId);
      Logger.info('ReaderPage', 'aboutToAppear done, chapters=%{public}d, simPages=%{public}d',
        this.chapters.length, this.simPages.length);

      // Bug8: 阅读时长统计
      this.readingStartTs = Date.now();
      this.readingTimerId = setInterval((): void => {
        const minutes = Math.floor((Date.now() - this.readingStartTs) / 60000);
        if (minutes >= 1) {
          PreferencesService.getInstance().addReadingMinutes(minutes);
          this.readingStartTs = Date.now();
        }
      }, 60000);
    } catch (e) {
      // 全局兜底：任何异常都不能卡住 loadingView
      clearTimeout(timeoutId);
      Logger.error('ReaderPage', 'aboutToAppear failed: %{public}s', JSON.stringify(e));
      this.loadError = this.loadError.length > 0 ? this.loadError : '加载失败，请重试';
      this.isLoading = false;
    }
  }

  aboutToDisappear() {
    this.disposed = true;
    this.saveProgress();
    if (this.readingStartTs > 0) {
      const minutes = Math.floor((Date.now() - this.readingStartTs) / 60000);
      if (minutes >= 1) {
        PreferencesService.getInstance().addReadingMinutes(minutes);
      }
      this.readingStartTs = 0;
    }
    if (this.readingTimerId >= 0) {
      clearInterval(this.readingTimerId);
      this.readingTimerId = -1;
    }
    KnockShareService.stopListening();
    if (this.timerId >= 0) {
      clearInterval(this.timerId);
      this.timerId = -1;
    }
    if (this.pendingTimerId >= 0) {
      clearTimeout(this.pendingTimerId);
      this.pendingTimerId = -1;
    }
    // 停止唱片旋转
    this.stopTtsRotate();
    // 销毁 TTS
    TtsService.getInstance().shutdown();
    // 兜底：恢复跟随系统颜色模式（防止异常退出时未恢复）
    try {
      this.ctx.getApplicationContext().setColorMode(ConfigurationConstant.ColorMode.COLOR_MODE_NOT_SET);
    } catch (e) { /* 忽略 */ }
  }

  // 拦截系统返回手势，确保走 saveProgressAndBack 正确保存阅读时长
  onBackPress(): boolean {
    this.saveProgressAndBack();
    return true;
  }

  onPageShow() {
    // 立即设色，无延迟，避免夜间模式切换后状态栏颜色延迟
    this.updateSystemBarColor();
    // 恢复定时器（从后台切回前台时重新启动）
    if (this.timerId < 0) {
      this.updateTimeBattery();
      this.timerId = setInterval((): void => { this.updateTimeBattery(); }, 10000);
    }
    if (this.readingTimerId < 0 && this.readingStartTs > 0) {
      this.readingTimerId = setInterval((): void => {
        const minutes = Math.floor((Date.now() - this.readingStartTs) / 60000);
        if (minutes >= 1) {
          PreferencesService.getInstance().addReadingMinutes(minutes);
          this.readingStartTs = Date.now();
        }
      }, 60000);
    }
  }

  onPageHide() {
    // 切到后台时暂停定时器，节省资源
    if (this.timerId >= 0) {
      clearInterval(this.timerId);
      this.timerId = -1;
    }
    if (this.readingTimerId >= 0) {
      clearInterval(this.readingTimerId);
      this.readingTimerId = -1;
    }
  }

  private updateTimeBattery(): void {
    const now = new Date();
    const h = now.getHours();
    const m = now.getMinutes();
    this.currentTime = `${h < 10 ? '0' + h : h}:${m < 10 ? '0' + m : m}`;
    try {
      this.batteryLevel = batteryInfo.batterySOC;
    } catch (e) {
      this.batteryLevel = 100;
    }
  }

  // ========== TTS 朗读 ==========

  /**
   * 开始朗读：从当前显示页的第一个段落开始
   * 交互模式：用户翻页后点朗读，会从当前页第一段开始；朗读中自动翻页跟随
   */
  private async startTts(): Promise<void> {
    const tts = TtsService.getInstance();
    this.ttsUserStopping = false;  // 用户主动开始，重置停止标记
    this.setupTtsCallback(tts);
    await this.startTtsForChapter(this.currentChapterIndex, this.getCurrentParagraphStartIdx());
  }

  /**
   * 朗读指定章节，从指定段落开始
   */
  private async startTtsForChapter(chapterIdx: number, startParagraphIdx: number): Promise<void> {
    await this.doStartTtsForChapter(chapterIdx, startParagraphIdx);
  }

  /**
   * 长按段落：从该段落开始朗读
   */
  private async startTtsFromParagraph(chapterIdx: number, paragraphIdx: number): Promise<void> {
    const tts = TtsService.getInstance();
    this.ttsUserStopping = false;  // 用户主动开始，重置停止标记
    this.setupTtsCallback(tts);
    promptAction.showToast({ message: `从第 ${paragraphIdx + 1} 段开始朗读` });
    await this.doStartTtsForChapter(chapterIdx, paragraphIdx);
  }

  /**
   * 统一设置 TTS 回调
   */
  private setupTtsCallback(tts: TtsService): void {
    tts.setCallback({
      onStateChange: (state: TtsState) => {
        this.ttsState = state;
        if (state === TtsState.PLAYING) {
          this.startTtsRotate();
        } else {
          this.stopTtsRotate();
        }
      },
      onParagraphChange: (idx: number, total: number, text: string) => {
        this.onTtsParagraphChange(idx, total);
      },
      onSubSegmentChange: (paraIdx: number, subIdx: number, subTotal: number, text: string) => {
        // 直接用 TTS 的段落索引更新高亮（不依赖 onParagraphChange 时序，避免偏差）
        if (paraIdx !== this.ttsParagraphIdx) {
          this.onTtsParagraphChange(paraIdx, this.ttsParagraphTotal);
        }
        this.ttsSegmentText = text;
        this.followTtsSubSegment(text);
      },
      onChapterComplete: () => {
        // 当前章节朗读完成，自动朗读下一章
        if (this.ttsUserStopping) return;
        if (this.ttsChapterIdx < this.chapters.length - 1) {
          this.startTtsForChapter(this.ttsChapterIdx + 1, 0);
        } else {
          // 全书朗读完成：停止 TTS 并重置状态（stop 会触发 onStateChange(READY) 停止唱片动画）
          this.ttsUserStopping = true;
          TtsService.getInstance().stop();
          this.showTtsBar = false;
          this.ttsParagraphIdx = -1;
          this.ttsParagraphTotal = 0;
          promptAction.showToast({ message: '全书朗读完成' });
        }
      },
      onError: (message: string) => {
        promptAction.showToast({ message });
        this.showTtsBar = false;
      }
    });
  }

  /**
   * 实际启动朗读指定章节（内部方法）
   */
  private async doStartTtsForChapter(chapterIdx: number, startParagraphIdx: number): Promise<void> {
    // 检查是否已被用户停止（跨章异步窗口内用户可能点了停止）
    if (this.ttsUserStopping) return;

    const tts = TtsService.getInstance();
    const paragraphs = this.getChapterParagraphs(chapterIdx);
    if (paragraphs.length === 0) {
      promptAction.showToast({ message: '当前章节无内容' });
      return;
    }

    this.showTtsBar = true;
    this.showToolbar = false;
    this.ttsChapterIdx = chapterIdx;
    this.ttsParagraphs = paragraphs;  // 缓存段落数组，供滚动估算用
    this.ttsParagraphTotal = paragraphs.length;
    this.ttsParagraphIdx = Math.max(0, Math.min(startParagraphIdx, paragraphs.length - 1));
    this.lastTtsParaIdx = -1;  // 重置，使第一次段落变化能触发滚动

    // 如果引擎未就绪，先初始化
    if (!tts.isReady()) {
      promptAction.showToast({ message: '正在加载语音引擎...' });
      await tts.init();
    }
    // 再次检查：await 期间用户可能点了停止
    if (this.ttsUserStopping) return;
    tts.speak(paragraphs, this.ttsParagraphIdx);
  }

  /**
   * 获取章节段落数组（已去除段首缩进，适合 TTS 朗读）
   */
  private getChapterParagraphs(chapterIdx: number): string[] {
    const raw = this.loadChapterContent(chapterIdx);
    const paras = this.extractParagraphs(raw);
    const result: string[] = [];
    for (const p of paras) {
      // 去除段首全角空格/半角空格缩进
      result.push(p.replace(/^[　\s]+/, ''));
    }
    return result;
  }

  /**
   * 获取当前显示页的第一个段落索引（朗读起始点）
   */
  private getCurrentParagraphStartIdx(): number {
    if (this.settings.flipMode === FlipMode.SLIDE) {
      // 瀑布流：用最近记录的段落
      if (this.lastViewedChapterIdx === this.currentChapterIndex && this.lastViewedParagraphIdx >= 0) {
        return this.lastViewedParagraphIdx;
      }
      return 0;
    } else {
      // 仿真：取当前页第一个 item 的 paragraphIndex
      const page = this.simPages[this.currentSimPageIndex];
      if (page && page.items.length > 0) {
        return page.items[0].paragraphIndex;
      }
      return 0;
    }
  }

  /**
   * TTS 段落变化回调：更新高亮 + 自动翻页跟随
   */
  private onTtsParagraphChange(idx: number, total: number): void {
    this.ttsParagraphIdx = idx;
    this.ttsParagraphTotal = total;

    if (this.settings.flipMode !== FlipMode.SLIDE) {
      // 仿真模式：确保朗读章节已加载到 simPages 窗口
      this.ensureChaptersInWindow(this.ttsChapterIdx);
      // 同步 currentChapterIndex
      if (this.ttsChapterIdx !== this.currentChapterIndex) {
        this.currentChapterIndex = this.ttsChapterIdx;
      }
      // 查找段落所在页并跳转
      let pageIdx = this.findParagraphSimPageIndex(this.ttsChapterIdx, idx);
      if (pageIdx < 0) {
        // 段落未找到（可能被合并到其他页），跳到章节第一页
        pageIdx = this.findSimPageIndexByChapter(this.ttsChapterIdx);
      }
      if (pageIdx >= 0 && pageIdx !== this.currentSimPageIndex) {
        this.ttsAutoFlipping = true;  // 标记 TTS 自动翻页，避免 onSimPageChange 跳读逻辑误触发
        this.currentSimPageIndex = pageIdx;
        this.swiperController.changeIndex(pageIdx);
      }
    } else {
      // 瀑布流：跟随朗读段落滚动
      if (this.ttsChapterIdx !== this.currentChapterIndex) {
        // 跨章：滚到对应章节 ListItem 顶部，不额外偏移
        this.currentChapterIndex = this.ttsChapterIdx;
        this.listScroller.scrollToIndex(this.ttsChapterIdx);
      }
      // 同章内：不主动跳转，由 followTtsSubSegment 处理滚动
    }
  }

  /**
   * 查找段落所在的仿真页索引
   */
  private findParagraphSimPageIndex(chapterIdx: number, paragraphIdx: number): number {
    for (let i = 0; i < this.simPages.length; i++) {
      const page = this.simPages[i];
      if (page.chapterIndex !== chapterIdx) continue;
      for (const item of page.items) {
        if (item.paragraphIndex === paragraphIdx) {
          return i;
        }
      }
    }
    return -1;
  }

  /**
   * 根据子段文本精确查找当前朗读位置所在页（解决段落跨页时不翻页问题）
   * 用子段后缀匹配：TTS 正在读到子段某处，应翻到包含子段结尾的页
   * 段落跨页时，前半在前页匹配成功但不翻页，后缀在后页匹配才翻页
   */
  private findPageBySubSegmentText(chapterIdx: number, subText: string): number {
    if (subText.length < 3) return -1;
    const normalize = (s: string): string => s.replace(/^[　\s]+/, '').trim();
    const normSub = normalize(subText);
    if (normSub.length < 3) return -1;

    // 取子段后 30 字符做匹配（TTS 正在读到子段结尾，应翻到包含结尾的页）
    const suffixLen = Math.min(30, normSub.length);
    const suffix = normSub.substring(normSub.length - suffixLen);

    // 遍历所有页，找最后一个包含子段后缀的页（避免段落跨页时停在前半页）
    let lastMatchPage = -1;
    for (let i = 0; i < this.simPages.length; i++) {
      const page = this.simPages[i];
      if (page.chapterIndex !== chapterIdx) continue;
      for (const item of page.items) {
        const normItem = normalize(item.text);
        if (normItem.includes(suffix) || suffix.includes(normItem.substring(Math.max(0, normItem.length - suffixLen)))) {
          lastMatchPage = i;
          break;  // 该页匹配成功，继续找下一页（可能后缀在更后面的页也匹配）
        }
      }
    }
    return lastMatchPage;
  }

  /**
   * 跟随 TTS 子段朗读进度翻页（段落跨页时也能准确跟随）
   */
  private followTtsSubSegment(subText: string): void {
    if (!this.showTtsBar || subText.length === 0) return;
    if (this.settings.flipMode === FlipMode.SLIDE) {
      // 瀑布流：段落变化时向下滚动一个段落高度，保持高亮段可见
      this.waterfallFollowScroll();
      return;
    }

    const pageIdx = this.findPageBySubSegmentText(this.ttsChapterIdx, subText);
    if (pageIdx >= 0 && pageIdx !== this.currentSimPageIndex) {
      this.ttsAutoFlipping = true;
      this.currentSimPageIndex = pageIdx;
      this.swiperController.changeIndex(pageIdx);
    }
  }

  /**
   * 瀑布流模式跟随朗读滚动：段落变化时向下滚动一个段落高度
   * 优先用 onAreaChange 测量的实际渲染高度，查不到才用字数估算
   */
  private lastTtsParaIdx: number = -1;
  private waterfallFollowScroll(): void {
    if (this.ttsParagraphIdx !== this.lastTtsParaIdx) {
      // 优先查实际渲染高度缓存
      const key = `${this.ttsChapterIdx}_${this.ttsParagraphIdx}`;
      const cached = this.paraHeightMap.get(key);
      let paraHeight: number;
      if (cached !== undefined) {
        paraHeight = cached;
      } else {
        // 查不到：用字数估算（行高公式与 buildChapterPages 保持一致）
        const fs = this.settings.fontSize;
        const contentW = Math.max(200, this.contentAreaWidth - this.settings.sideMargin * 2);
        const charsPerLine = Math.max(1, Math.floor(contentW / fs));
        const paraText = (this.ttsParagraphIdx >= 0 && this.ttsParagraphIdx < this.ttsParagraphs.length)
          ? this.ttsParagraphs[this.ttsParagraphIdx] : this.ttsSegmentText;
        const paraLines = Math.max(1, Math.ceil(paraText.length / charsPerLine));
        const perLine = fs * 1.15 + fs * Math.max(0, this.settings.lineSpacing - 1);
        paraHeight = paraLines * perLine + (this.settings.paraSpacing ? Math.round(fs * 0.7) : 0);
      }
      this.listScroller.scrollBy(0, paraHeight);
      this.lastTtsParaIdx = this.ttsParagraphIdx;
    }
  }

  /**
   * 判断段落是否需要高亮（当前朗读段落）
   */
  private isParagraphHighlighted(chapterIdx: number, paragraphIdx: number): boolean {
    return this.showTtsBar
      && this.ttsChapterIdx === chapterIdx
      && this.ttsParagraphIdx === paragraphIdx;
  }

  /**
   * 朗读高亮色（跟随夜间模式）
   */
  private effectiveHighlightColor(): ResourceColor {
    return this.settings.nightMode ? '#335690E2' : '#33FFD54A';
  }

  /**
   * 记录用户当前查看的页面的第一个段落（朗读恢复点）
   */
  private recordLastViewedParagraph(): void {
    if (this.settings.flipMode === FlipMode.SLIDE) {
      this.lastViewedChapterIdx = this.currentChapterIndex;
      this.lastViewedParagraphIdx = 0;
    } else {
      const page = this.simPages[this.currentSimPageIndex];
      if (page && page.items.length > 0) {
        this.lastViewedChapterIdx = page.chapterIndex;
        this.lastViewedParagraphIdx = page.items[0].paragraphIndex;
      }
    }
  }

  private toggleTtsPlayPause(): void {
    const tts = TtsService.getInstance();
    if (this.ttsState === TtsState.PLAYING) {
      tts.pause();
    } else if (this.ttsState === TtsState.PAUSED) {
      // 暂停后用户翻页了：从当前页重新开始朗读；否则恢复原位置
      if (this.settings.flipMode !== FlipMode.SLIDE) {
        const pageIdx = this.findParagraphSimPageIndex(this.ttsChapterIdx, this.ttsParagraphIdx);
        if (pageIdx >= 0 && pageIdx !== this.currentSimPageIndex) {
          this.startTts();
          return;
        }
      }
      tts.resume();
    } else {
      this.startTts();
    }
  }

  private stopTts(): void {
    this.ttsUserStopping = true;  // 标记用户主动停止，阻止自动下一章
    TtsService.getInstance().stop();
    this.showTtsBar = false;
    this.ttsParagraphIdx = -1;
    this.ttsParagraphTotal = 0;
    this.stopTtsRotate();
  }

  /**
   * 启动唱片旋转动画（播放时）
   * 使用 animateTo 驱动原生动画，避免 setInterval 每帧触发 @State 更新
   */
  private startTtsRotate(): void {
    if (this.ttsRotating) return;
    this.ttsRotating = true;
    this.ttsRotateAngle = 0;
    animateTo({
      duration: 3000,
      iterations: -1,
      curve: Curve.Linear,
      playMode: PlayMode.Normal
    }, () => {
      this.ttsRotateAngle = 360;
    });
  }

  /**
   * 停止唱片旋转动画
   * 用 0 时长 animateTo 覆盖无限循环动画
   */
  private stopTtsRotate(): void {
    if (!this.ttsRotating) return;
    this.ttsRotating = false;
    animateTo({ duration: 0 }, () => {
      this.ttsRotateAngle = this.ttsRotateAngle % 360;
    });
  }

  build() {
    Stack() {
      if (this.isLoading) {
        this.loadingView()
      } else if (this.loadError.length > 0) {
        this.errorView()
      } else {
        // 顶部条 + 正文 + 底部状态栏放在同一个 Column 内，作为一个整体渲染
        // 避免之前 Stack 层叠 + position 绝对定位导致的"顶部先渲染正文后渲染"问题
        Column() {
          // 状态栏占位（让背景色覆盖状态栏区域）
          Column()
            .width('100%')
            .height(this.statusBarHeight)

          // 顶部章节条（‹ + 章节名，固定 40vp）
          this.topChapterBar()

          // 正文区（瀑布流 / 仿真翻页）
          Column() {
            if (this.settings.flipMode === FlipMode.SLIDE) {
              this.waterfallView()
            } else {
              this.simulationView()
            }
          }
          .width('100%')
          .layoutWeight(1)
          .backgroundColor(this.effectiveBgColor())
          .onAreaChange((_old: Area, area: Area) => {
            const newHeight = area.height as number;
            const newWidth = area.width as number;
            if (!newHeight || !newWidth) return;
            if (newHeight < 100 || newWidth < 100) return;

            // 正文区可用高度直接来自 area（已经是扣除顶栏底栏后的高度）
            if (!this.areaInitialized) {
              this.areaInitialized = true;
              const oldH = this.contentAreaHeight;
              const oldW = this.contentAreaWidth;
              this.contentAreaHeight = newHeight;
              this.contentAreaWidth = newWidth;
              if (Math.abs(newHeight - oldH) > 8 || Math.abs(newWidth - oldW) > 8) {
                if (!this.isLoading && this.chapters.length > 0 && this.builtChapters.size > 0) {
                  this.rebuildAllSimPages();
                }
              }
              return;
            }

            const hChanged = Math.abs(newHeight - this.contentAreaHeight) > 8;
            const wChanged = Math.abs(newWidth - this.contentAreaWidth) > 8;
            if (hChanged) this.contentAreaHeight = newHeight;
            if (wChanged) this.contentAreaWidth = newWidth;
            if ((hChanged || wChanged) && !this.isLoading && this.chapters.length > 0) {
              if (this.pendingTimerId >= 0) {
                clearTimeout(this.pendingTimerId);
              }
              this.pendingTimerId = setTimeout(() => {
                if (this.builtChapters.size === 0) {
                  this.ensureChaptersInWindow(this.currentChapterIndex);
                  this.currentSimPageIndex = this.findSimPageIndexByChapter(this.currentChapterIndex);
                } else {
                  this.rebuildAllSimPages();
                }
              }, 200);
            }
          })

          // 底部状态栏
          this.bottomStatusBarContent()

          // 底部导航条占位（让背景色覆盖导航条区域）
          Column()
            .width('100%')
            .height(Math.max(28, this.navBarHeight))
        }
        .width('100%')
        .height('100%')
        .backgroundColor(this.effectiveBgColor())

        // 全屏覆盖层：工具栏、目录、设置面板、TTS 控制条、自定义颜色选择器
        if (this.showToolbar) {
          this.readerToolbar()
        }
        if (this.showChapterSheet) {
          this.chapterSheet()
        }
        if (this.showSettingsSheet) {
          this.settingsSheet()
        }
        if (this.showTtsBar) {
          this.ttsControlBar()
        }
        if (this.showCustomColorPicker) {
          this.customColorPicker()
        }
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor(this.effectiveBgColor())
    .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
  }

  /**
   * 自定义页面转场：opacity + scale 卡片弹出（统一入场出场动效）
   * - 入场：从 0.96 缩放 + 透明度 0→1，整体卡片弹出感，无方向性
   * - 出场：反向缩小淡出
   * 替代 router 默认的"从右往左推入"，避免与 expandSafeArea 顶部状态栏变色不同步
   * 同时避免"从右往左 + 从下往上"杂糅的方向感冲突
   */
  pageTransition() {
    PageTransitionEnter({ duration: 280, curve: Curve.EaseOut })
      .opacity(0)
      .scale({ x: 0.96, y: 0.96 })
    PageTransitionExit({ duration: 220, curve: Curve.EaseIn })
      .opacity(0)
      .scale({ x: 0.96, y: 0.96 })
  }

  // ========== 内容区 ==========

  @Builder
  waterfallView() {
    List({ scroller: this.listScroller, initialIndex: this.currentChapterIndex }) {
      LazyForEach(this.chapterSource, (chapter: ChapterInfo, index: number) => {
        ListItem() {
          Column() {
            // 章节标题（紧凑）
            Text(chapter.title)
              .fontSize(20)
              .fontWeight(FontWeight.Bold)
              .fontColor(this.effectiveTextColor())
              .fontFamily(this.fontValue())
              .width('100%')
              .padding({ top: 16, bottom: 12, left: this.settings.sideMargin, right: this.settings.sideMargin })
              .textAlign(TextAlign.Center)

            // 正文：按段落渲染，支持 TTS 段落高亮
            Column() {
              ForEach(this.extractParagraphs(this.loadChapterContent(index)), (para: string, pIdx: number) => {
                Text(para)
                  .fontSize(this.settings.fontSize)
                  .lineHeight(
                    this.settings.fontSize * 1.15 +
                    this.settings.fontSize * Math.max(0, this.settings.lineSpacing - 1)
                  )
                  .fontColor(this.effectiveTextColor())
                  .fontFamily(this.fontValue())
                  .width('100%')
                  .textAlign(TextAlign.Start)
                  .textIndent(this.settings.fontSize * 2)
                  .backgroundColor(this.isParagraphHighlighted(index, pIdx)
                    ? this.effectiveHighlightColor() : Color.Transparent)
                  .animation({ duration: 200, curve: Curve.EaseOut })
                  .borderRadius(4)
                  .margin({
                    top: pIdx > 0 && this.settings.paraSpacing
                      ? Math.round(this.settings.fontSize * 0.7) : 0
                  })
                  .gesture(
                    LongPressGesture()
                      .onAction(() => {
                        this.startTtsFromParagraph(index, pIdx);
                      })
                  )
                  .onAreaChange((_old: Area, area: Area) => {
                    // 记录段落实际渲染高度（含 margin），用于 TTS 滚动跟随
                    const h = area.height as number;
                    if (h > 0) {
                      const margin = pIdx > 0 && this.settings.paraSpacing
                        ? Math.round(this.settings.fontSize * 0.7) : 0;
                      this.paraHeightMap.set(`${index}_${pIdx}`, h + margin);
                    }
                  })
              }, (para: string, pIdx: number) => `${chapter.index}_${pIdx}`)
            }
            .width('100%')
            .alignItems(HorizontalAlign.Start)
            .padding({ left: this.settings.sideMargin, right: this.settings.sideMargin, bottom: 40 })
          }
          .width('100%')
        }
      }, (chapter: ChapterInfo) => `${chapter.index}`)
    }
    .scrollBar(BarState.Off)
    .width('100%')
    .height('100%')
    .backgroundColor(this.effectiveBgColor())
    .onClick((event: ClickEvent) => {
      this.onContentClick(event.x, event.y);
    })
    .onScrollIndex((start: number, end: number) => {
      if (start >= 0 && start < this.chapters.length) {
        this.currentChapterIndex = start;
        ContinueService.saveContext(this.book.id, start, 0);
      }
    })
    .onScroll((scrollOffset: number, scrollState: ScrollState) => {
      // 记录当前滚动偏移，用于切换到 SIMULATION 时按比例定位页面
      // scrollOffset 是本次滚动的增量，需要累加
      this.slideScrollY += scrollOffset;
      if (this.slideScrollY < 0) this.slideScrollY = 0;
    })
  }

  @Builder
  simulationView() {
    Stack() {
      Swiper(this.swiperController) {
        ForEach(this.simPages, (page: SimPage, index: number) => {
          SimPageView({
            page: page,
            settings: this.settings,
            bgColor: this.effectiveBgColor(),
            textColor: this.effectiveTextColor(),
            highlightColor: this.effectiveHighlightColor(),
            highlightChapterIdx: this.ttsChapterIdx,
            highlightParagraphIdx: this.ttsParagraphIdx,
            onParagraphLongPress: (chapterIdx: number, paragraphIdx: number) => {
              this.startTtsFromParagraph(chapterIdx, paragraphIdx);
            }
          })
        }, (page: SimPage) => `${page.chapterIndex}_${page.pageIndex}`)
      }
      .index(this.currentSimPageIndex)
      .indicator(false)
      .loop(false)
      .duration(450)
      .curve(Curve.EaseInOut)
      .itemSpace(0)
      .cachedCount(2)
      .onChange((index: number) => {
        this.onSimPageChange(index);
      })
      .width('100%')
      .height('100%')
      .backgroundColor(this.effectiveBgColor())
      .onClick((event: ClickEvent) => {
        this.onContentClick(event.x, event.y);
      })
    }
    .width('100%')
    .height('100%')
    .backgroundColor(this.effectiveBgColor())
  }

  // ========== 顶部章节条 ==========
  // 与正文在同一个 Column 内，作为整体渲染（不再用 position 绝对定位）
  // 加载完成前不显示章节名，避免进入/退出时闪现

  @Builder
  topChapterBar() {
    Row() {
      Text('‹')
        .fontSize(24)
        .fontColor(this.effectiveTextColor())
        .padding({ left: 14, right: 10, top: 4, bottom: 4 })
        .onClick((): void => { this.saveProgressAndBack(); })

      // 加载完成且未退出时才显示章节名，避免转场闪现
      Text(this.isExiting ? '' : this.currentChapterTitle())
        .fontSize(15)
        .fontColor(this.effectiveTextColor())
        .opacity(0.6)  // 低透明度，弱化顶栏存在感，与正文融为一体
        .layoutWeight(1)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .textAlign(TextAlign.Start)
    }
    .width('100%')
    .height(40)
    .alignItems(VerticalAlign.Center)
    .onClick((): void => {
      if (!this.showToolbar) {
        this.showToolbar = true;
      }
    })
  }

  // ========== 底部状态栏 ==========
  // 与正文在同一个 Column 内，作为整体渲染（不再用 position 绝对定位）

  @Builder
  bottomStatusBarContent() {
    Row() {
      Text(`${this.readPercent()}%`)
        .fontSize(11)
        .fontColor(this.effectiveTextColor())
        .opacity(0.45)

      Blank()

      Text(this.currentTime)
        .fontSize(11)
        .fontColor(this.effectiveTextColor())
        .opacity(0.45)
    }
    .width('100%')
    .height(24)
    .padding({ left: this.settings.sideMargin, right: this.settings.sideMargin, bottom: 6 })
    .alignItems(VerticalAlign.Center)
  }

  // ========== 工具栏 ==========
  // 半透明遮罩 + 顶部底部条，中间区域透明能看到正文
  // 顶部 ‹ 和书名的结构与 topChapterBar 完全一致，确保位置统一

  @Builder
  readerToolbar() {
    Column() {
      // 顶部条：状态栏占位 + 返回+书名（与 topChapterBar 结构一致）
      Column() {
        Column()
          .width('100%')
          .height(this.statusBarHeight)

        Row() {
          Text('‹')
            .fontSize(24)
            .fontColor(this.effectiveTextColor())
            .padding({ left: 14, right: 10, top: 4, bottom: 4 })
            .onClick((): void => { this.saveProgressAndBack(); })

          Text(this.book.title)
            .fontSize(15)
            .fontColor(this.effectiveTextColor())
            .opacity(0.85)
            .layoutWeight(1)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .textAlign(TextAlign.Start)
        }
        .width('100%')
        .height(40)
        .alignItems(VerticalAlign.Center)
      }
      .width('100%')
      .backgroundColor(this.effectiveToolbarBg())

      // 中间区域：半透明遮罩，点击退出工具栏（能看到正文轮廓）
      Column()
        .width('100%')
        .layoutWeight(1)
        .backgroundColor('#40000000')
        .onClick((): void => {
          this.showToolbar = false;
          this.showChapterSheet = false;
          this.showSettingsSheet = false;
        })

      // 底部条：目录 / 夜间 / 设置
      // 图标和文字用固定行高 + space:6 避免重叠，所有图标用 width('100%')+textAlign(Center) 居中
      Row() {
        Column({ space: 6 }) {
          Text('☰')
            .fontSize(22)
            .fontColor(this.effectiveTextColor())
            .width('100%')
            .textAlign(TextAlign.Center)
            .lineHeight(28)
          Text('目录')
            .fontSize(11)
            .fontColor(this.effectiveTextColor())
            .opacity(0.7)
            .lineHeight(14)
        }
        .width('33.33%')
        .alignItems(HorizontalAlign.Center)
        .justifyContent(FlexAlign.Center)
        .padding({ top: 10, bottom: 10 })
        .onClick((): void => { this.showToolbar = false; this.showChapterSheet = true; })

        Column({ space: 6 }) {
          Text(this.settings.nightMode ? '☀' : '☾')
            .fontSize(22)
            .fontColor(this.effectiveTextColor())
            .width('100%')
            .textAlign(TextAlign.Center)
            .lineHeight(28)
          Text(this.settings.nightMode ? '白天' : '夜间')
            .fontSize(11)
            .fontColor(this.effectiveTextColor())
            .opacity(0.7)
            .lineHeight(14)
        }
        .width('33.33%')
        .alignItems(HorizontalAlign.Center)
        .justifyContent(FlexAlign.Center)
        .padding({ top: 10, bottom: 10 })
        .onClick((): void => { this.toggleNightMode(); })

        Column({ space: 6 }) {
          Text('⚙')
            .fontSize(22)
            .fontColor(this.effectiveTextColor())
            .width('100%')
            .textAlign(TextAlign.Center)
            .lineHeight(28)
          Text('设置')
            .fontSize(11)
            .fontColor(this.effectiveTextColor())
            .opacity(0.7)
            .lineHeight(14)
        }
        .width('33.33%')
        .alignItems(HorizontalAlign.Center)
        .justifyContent(FlexAlign.Center)
        .padding({ top: 10, bottom: 10 })
        .onClick((): void => { this.showToolbar = false; this.showSettingsSheet = true; })
      }
      .width('100%')
      .padding({ bottom: Math.max(28, this.navBarHeight) })
      .backgroundColor(this.effectiveToolbarBg())
    }
    .width('100%')
    .height('100%')
    .transition(TransitionEffect.OPACITY.animation({ duration: 200, curve: Curve.EaseOut }))
  }

  // ========== TTS 朗读控制条（右下角唱片样式） ==========
  // 简化版：只有主按钮(播放/暂停) + 关闭按钮

  @Builder
  ttsControlBar() {
    Row({ space: 12 }) {
      // 左侧：关闭按钮（用 Text 组件，确保 ✕ 完整显示）
      Text('✕')
        .fontSize(18)
        .fontColor(this.effectiveTextColor())
        .width(36)
        .height(36)
        .lineHeight(36)
        .textAlign(TextAlign.Center)
        .borderRadius(18)
        .backgroundColor(this.effectiveToolbarBg())
        .border({ width: 0.5, color: this.effectiveTextColor() })
        .onClick((): void => { this.stopTts(); })

      // 右侧：唱片主按钮（点击播放/暂停，播放时旋转）
      Stack() {
        // 唱片底盘（旋转层）
        Column() {
          Stack() {
            // 外圈黑色圆盘
            Circle({ width: 56, height: 56 })
              .fill('#1A1A1A')
            // 同心圆纹理环1
            Circle({ width: 48, height: 48 })
              .fill('#1A1A1A')
              .stroke('#333333')
              .strokeWidth(1)
            // 同心圆纹理环2
            Circle({ width: 40, height: 40 })
              .fill('#1A1A1A')
              .stroke('#2A2A2A')
              .strokeWidth(1)
            // 中心彩色标签
            Circle({ width: 20, height: 20 })
              .fill(this.ttsState === TtsState.PLAYING ? '#FF6B35' : '#5B8DEF')
            // 中心孔
            Circle({ width: 6, height: 6 })
              .fill('#FFFFFF')
          }
          .width(56)
          .height(56)
        }
        .width(56)
        .height(56)
        .rotate({ angle: this.ttsRotateAngle })

        // 不旋转的中心图标（播放/暂停）
        Text(this.ttsState === TtsState.PLAYING ? '⏸' : '▶')
          .fontSize(14)
          .fontColor('#FFFFFF')
          .textAlign(TextAlign.Center)
          .width(20)
          .height(20)
          .textAlign(TextAlign.Center)
      }
      .width(56)
      .height(56)
      .alignContent(Alignment.Center)
      .onClick((): void => { this.toggleTtsPlayPause(); })
    }
    .alignItems(VerticalAlign.Center)
    .padding({ left: 12, right: 12, top: 6, bottom: 6 })
    .borderRadius(36)
    .backgroundColor(this.effectiveToolbarBg())
    .shadow({ radius: 12, color: '#66000000', offsetX: 0, offsetY: 4 })
    // 自适应定位：放在屏幕右下角，避开屏幕中心
    // 平板横屏屏幕很宽，用百分比会导致控件停在屏幕中间；改用绝对坐标
    // contentAreaWidth/contentAreaHeight 通过 onAreaChange 动态更新，旋转/分屏自动跟随
    // 控件宽约 120vp，距右边距 16vp；距底部 100vp（避开底部导航条和工具栏）
    .position({
      x: Math.max(16, this.contentAreaWidth - 136),
      y: Math.max(16, this.contentAreaHeight - 100)
    })
    .transition(TransitionEffect.scale({ x: 0.5, y: 0.5 })
      .combine(TransitionEffect.OPACITY)
      .animation({ duration: 250, curve: Curve.EaseOut }))
  }

  // ========== 目录卡片（从底部滑出） ==========

  @Builder
  chapterSheet() {
    Column() {
      // 遮罩
      Blank().layoutWeight(1)
      Column() {
        // 标题行
        Row() {
          Text('目录')
            .fontSize(18)
            .fontWeight(FontWeight.Bold)
            .fontColor(this.effectiveTextColor())
          Blank()
          Text('✕')
            .fontSize(18)
            .fontColor(this.effectiveTextColor())
            .padding({ left: 12, right: 12 })
            .onClick((): void => { this.showChapterSheet = false; })
        }
        .width('100%')
        .padding({ left: 20, right: 16, top: 20, bottom: 12 })

        // 搜索框
        TextInput({ placeholder: '搜索章节...', text: this.searchChapterText })
          .width('90%')
          .height(38)
          .fontSize(14)
          .fontColor(this.effectiveTextColor())
          .margin({ bottom: 8 })
          .onChange((val: string) => {
            this.searchChapterText = val;
            this.filterChapters(val);
          })

        // 章节列表（用 List 实现懒加载，避免 1500 章全量渲染）
        if (this.filteredChapters.length === 0) {
          Column() {
            Text('未找到匹配章节')
              .fontSize(14)
              .fontColor(this.effectiveTextColor())
              .margin({ top: 40 })
          }
          .layoutWeight(1)
          .width('100%')
        } else {
          List({ initialIndex: Math.max(0, this.currentChapterIndex - 3) }) {
            ForEach(this.filteredChapters, (chapter: ChapterInfo) => {
              ListItem() {
                Row() {
                  Text(chapter.title)
                    .fontSize(15)
                    .fontColor(chapter.index === this.currentChapterIndex
                      ? $r('app.color.primary_color') : this.effectiveTextColor())
                    .fontWeight(chapter.index === this.currentChapterIndex
                      ? FontWeight.Bold : FontWeight.Regular)
                    .layoutWeight(1)
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                  if (chapter.index === this.currentChapterIndex) {
                    Text('▶')
                      .fontSize(12)
                      .fontColor($r('app.color.primary_color'))
                      .margin({ left: 8 })
                  }
                }
                .width('100%')
                .padding({ left: 20, right: 20, top: 14, bottom: 14 })
                .border({ width: { bottom: 0.5 }, color: $r('app.color.divider_color') })
                .onClick((): void => {
                  this.seekChapter(chapter.index);
                  this.showChapterSheet = false;
                })
              }
            }, (chapter: ChapterInfo) => `${chapter.index}`)
          }
          .layoutWeight(1)
          .scrollBar(BarState.Off)
          .cachedCount(5)
        }
      }
      .width('100%')
      .height('70%')
      .backgroundColor(this.effectiveToolbarBg())
      .borderRadius({ topLeft: 20, topRight: 20 })
      .backgroundBlurStyle(BlurStyle.COMPONENT_REGULAR)
      .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.BOTTOM])
    }
    .width('100%')
    .height('100%')
    .backgroundColor($r('app.color.mask_bg'))
    .transition(TransitionEffect.OPACITY.animation({ duration: 250, curve: Curve.EaseOut }))
    .onClick((): void => { this.showChapterSheet = false; })
  }

  // ========== 设置面板（从底部滑出） ==========

  @Builder
  settingsSheet() {
    Column() {
      Blank().layoutWeight(1)
      Column() {
        // 标题行
        Row() {
          Text('阅读设置')
            .fontSize(18)
            .fontWeight(FontWeight.Bold)
            .fontColor(this.effectiveTextColor())
          Blank()
          Text('✕')
            .fontSize(18)
            .fontColor(this.effectiveTextColor())
            .padding({ left: 12, right: 12 })
            .onClick((): void => { this.showSettingsSheet = false; })
        }
        .width('100%')
        .padding({ left: 20, right: 16, top: 20, bottom: 12 })

        Scroll() {
          Column() {
            // 亮度
            this.sectionLabel('亮度')
            Row() {
              Slider({
                value: this.settings.brightness,
                min: 0.1,
                max: 1.0,
                step: 0.1,
                style: SliderStyle.OutSet
              })
                .layoutWeight(1)
                .onChange((val: number, mode: SliderChangeMode) => {
                  if (mode === SliderChangeMode.End || mode === SliderChangeMode.Click) {
                    this.setBrightness(Math.round(val * 10) / 10);
                  }
                })
              Text(`${Math.round(this.settings.brightness * 100)}%`)
                .fontSize(14)
                .fontColor(this.effectiveTextColor())
                .width(48)
                .textAlign(TextAlign.Center)
            }
            .width('100%')
            .padding({ left: 20, right: 20, top: 4, bottom: 8 })

            // 字号
            this.sectionLabel('字号')
            Row() {
              Slider({
                value: this.settings.fontSize,
                min: 14,
                max: 32,
                step: 1,
                style: SliderStyle.OutSet
              })
                .layoutWeight(1)
                .onChange((val: number, mode: SliderChangeMode) => {
                  if (mode === SliderChangeMode.End || mode === SliderChangeMode.Click) {
                    this.updateSettings({ fontSize: Math.floor(val) });
                    this.saveSettings();
                  }
                })
              Text(`${this.settings.fontSize}`)
                .fontSize(14)
                .fontColor(this.effectiveTextColor())
                .width(40)
                .textAlign(TextAlign.Center)
            }
            .width('100%')
            .padding({ left: 20, right: 20, top: 4, bottom: 8 })

            // 间距
            this.sectionLabel('行距')
            Row() {
              Slider({
                value: this.settings.lineSpacing,
                min: 1.2,
                max: 2.5,
                step: 0.1,
                style: SliderStyle.OutSet
              })
                .layoutWeight(1)
                .onChange((val: number, mode: SliderChangeMode) => {
                  if (mode === SliderChangeMode.End || mode === SliderChangeMode.Click) {
                    this.updateSettings({ lineSpacing: Math.round(val * 10) / 10 });
                    this.saveSettings();
                  }
                })
              Text(`${this.settings.lineSpacing.toFixed(1)}`)
                .fontSize(14)
                .fontColor(this.effectiveTextColor())
                .width(40)
                .textAlign(TextAlign.Center)
            }
            .width('100%')
            .padding({ left: 20, right: 20, top: 4, bottom: 8 })

            // 字体
            this.sectionLabel('字体')
            Row() {
              this.fontBtn('系统', FontFamily.SYSTEM)
              this.fontBtn('黑体', FontFamily.HEITI)
              this.fontBtn('宋体', FontFamily.SONGTI)
              this.fontBtn('楷体', FontFamily.KAITI)
              this.fontBtn('等宽', FontFamily.MONO)
            }
            .width('100%')
            .padding({ left: 20, right: 20, top: 4, bottom: 8 })
            .justifyContent(FlexAlign.SpaceAround)

            // 背景颜色
            this.sectionLabel('背景')
            Row() {
              ForEach(BG_THEME_LIST, (theme: BgTheme) => {
                this.themeColorBtn(theme)
              }, (theme: BgTheme) => theme)
            }
            .width('100%')
            .padding({ left: 20, right: 20, top: 4, bottom: 8 })
            .justifyContent(FlexAlign.SpaceAround)

            // 翻页方式
            this.sectionLabel('翻页方式')
            Row() {
              this.flipModeBtn('上下滑动', FlipMode.SLIDE)
              this.flipModeBtn('左右翻页', FlipMode.SIMULATION)
            }
            .width('100%')
            .padding({ left: 20, right: 20, top: 4, bottom: 8 })
            .justifyContent(FlexAlign.SpaceAround)

            // 段落间空行
            this.sectionLabel('段落间空行')
            Row() {
              Text('段落间空行')
                .fontSize(14)
                .fontColor(this.effectiveTextColor())
                .layoutWeight(1)
              Toggle({ type: ToggleType.Switch, isOn: this.settings.paraSpacing })
                .onChange((isOn: boolean) => {
                  this.updateSettings({ paraSpacing: isOn });
                  this.saveSettings();
                  this.rebuildPagesOnSettingChange();
                })
            }
            .width('100%')
            .padding({ left: 20, right: 20, top: 4, bottom: 8 })

            // 左右边距
            this.sectionLabel('左右边距')
            Row() {
              Slider({
                value: this.settings.sideMargin,
                min: 16,
                max: 48,
                step: 2,
                style: SliderStyle.OutSet
              })
                .layoutWeight(1)
                .onChange((val: number, mode: SliderChangeMode) => {
                  if (mode === SliderChangeMode.End || mode === SliderChangeMode.Click) {
                    this.updateSettings({ sideMargin: Math.round(val) });
                    this.saveSettings();
                    this.rebuildPagesOnSettingChange();
                  }
                })
              Text(`${this.settings.sideMargin}`)
                .fontSize(14)
                .fontColor(this.effectiveTextColor())
                .width(40)
                .textAlign(TextAlign.Center)
            }
            .width('100%')
            .padding({ left: 20, right: 20, top: 4, bottom: 20 })
          }
          .width('100%')
        }
        .scrollBar(BarState.Off)
        .constraintSize({ maxHeight: '70%' })
      }
      .width('100%')
      .backgroundColor(this.effectiveToolbarBg())
      .borderRadius({ topLeft: 20, topRight: 20 })
      .backgroundBlurStyle(BlurStyle.COMPONENT_REGULAR)
      .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.BOTTOM])
    }
    .width('100%')
    .height('100%')
    .backgroundColor($r('app.color.mask_bg'))
    .transition(TransitionEffect.OPACITY.animation({ duration: 250, curve: Curve.EaseOut }))
    .onClick((): void => { this.showSettingsSheet = false; })
  }

  @Builder
  sectionLabel(label: string) {
    Text(label)
      .fontSize(14)
      .fontColor(this.effectiveTextColor())
      .fontWeight(FontWeight.Medium)
      .width('100%')
      .padding({ left: 20, right: 20, top: 12, bottom: 4 })
  }

  @Builder
  fontBtn(label: string, font: FontFamily) {
    Text(label)
      .fontSize(14)
      .fontColor(this.settings.fontFamily === font
        ? Color.White : this.effectiveTextColor())
      .padding({ left: 16, right: 16, top: 8, bottom: 8 })
      .borderRadius(16)
      .backgroundColor(this.settings.fontFamily === font
        ? $r('app.color.primary_color') : $r('app.color.group_bg_normal'))
      .onClick((): void => {
        if (this.settings.fontFamily === font) return;
        // 字体改变会影响文本测量高度，必须重建分页保持位置一致
        // 记录当前位置，重建后用文本匹配定位
        const keepChapter = this.currentChapterIndex;
        let matchText = '';
        let matchParaIdx = -1;
        if (this.settings.flipMode === FlipMode.SIMULATION && this.simPages.length > 0) {
          const page = this.simPages[this.currentSimPageIndex];
          if (page && page.items.length > 0) {
            matchText = page.items[0].text.replace(/^　+/, '').substring(0, 20);
            matchParaIdx = page.items[0].paragraphIndex;
          }
        }
        this.updateSettings({ fontFamily: font });
        // 字体改变影响测量高度，重建分页
        if (this.settings.flipMode === FlipMode.SIMULATION && this.chapters.length > 0) {
          // 跳过 rebuildSimPagesFromBuilt 的位置重置，由这里统一设置 currentSimPageIndex
          // 避免 Swiper 响应两次 currentSimPageIndex 变化导致最终停在章节首页
          this.skipPositionReset = true;
          this.builtChapters.clear();
          this.chapterFirstPageIdx.clear();
          this.simPages = [];
          this.ensureChaptersInWindow(keepChapter);
          this.skipPositionReset = false;
          const chapterFirstPage = this.chapterFirstPageIdx.get(keepChapter) ?? 0;
          let targetPage = chapterFirstPage;
          if (matchParaIdx >= 0) {
            for (let i = chapterFirstPage; i < this.simPages.length; i++) {
              const page = this.simPages[i];
              if (page.chapterIndex !== keepChapter) break;
              const hasPara = page.items.some(item => item.paragraphIndex === matchParaIdx);
              if (hasPara) {
                targetPage = i;
                break;
              }
              const lastPara = page.items[page.items.length - 1].paragraphIndex;
              if (lastPara >= matchParaIdx) {
                targetPage = i;
                break;
              }
            }
          }
          this.currentSimPageIndex = targetPage;
        }
        this.saveSettingsOnly();
      })
  }

  @Builder
  themeColorBtn(theme: BgTheme) {
    Column() {
      if (theme === BgTheme.CUSTOM) {
        // 自定义背景色：显示当前 customBgColor，带 🎨 图标标识
        Stack() {
          Row()
            .width(40)
            .height(40)
            .borderRadius(20)
            .backgroundColor(this.settings.customBgColor)
          Text('🎨')
            .fontSize(14)
        }
        .width(40)
        .height(40)
        .border({ width: this.settings.bgTheme === BgTheme.CUSTOM ? 3 : 0.5,
          color: this.settings.bgTheme === BgTheme.CUSTOM
            ? $r('app.color.primary_color') : $r('app.color.divider_color') })
        .borderRadius(20)
      } else {
        Row()
          .width(40)
          .height(40)
          .borderRadius(20)
          .backgroundColor(getThemeColors(theme).background)
          .border({ width: this.settings.bgTheme === theme ? 3 : 0.5,
            color: this.settings.bgTheme === theme
              ? $r('app.color.primary_color') : $r('app.color.divider_color') })
      }
    }
    .onClick((): void => {
      if (theme === BgTheme.CUSTOM) {
        // 自定义主题：从当前 customBgColor 解析 RGB 初始化滑块，弹出选择器
        const hex = this.settings.customBgColor.replace('#', '');
        if (hex.length >= 6) {
          this.customColorR = parseInt(hex.substring(0, 2), 16);
          this.customColorG = parseInt(hex.substring(2, 4), 16);
          this.customColorB = parseInt(hex.substring(4, 6), 16);
        }
        // 选中 CUSTOM 主题（若尚未选中）
        if (this.settings.bgTheme !== BgTheme.CUSTOM) {
          this.updateSettings({ bgTheme: BgTheme.CUSTOM });
          this.saveSettingsOnly();
          this.updateSystemBarColor();
        }
        this.showCustomColorPicker = true;
      } else {
        this.updateSettings({ bgTheme: theme });
        // 主题色不影响分页布局，不重建 simPages 避免抖动
        this.saveSettingsOnly();
        this.updateSystemBarColor();
      }
    })
  }

  /**
   * 将当前 RGB 滑块值转为 hex 字符串
   */
  private customColorHex(): string {
    const toHex = (n: number): string => {
      const clamped = Math.max(0, Math.min(255, Math.round(n)));
      const s = clamped.toString(16);
      return s.length < 2 ? '0' + s : s;
    };
    return `#${toHex(this.customColorR)}${toHex(this.customColorG)}${toHex(this.customColorB)}`;
  }

  /**
   * 预设自定义背景色色板
   */
  private static readonly CUSTOM_COLOR_PRESETS: string[] = [
    '#F5EFDC', '#F0E6C8', '#CCE8CF', '#D8C8B6',
    '#E8D8B8', '#D4E6F1', '#F5E6E6', '#E8E8F5',
    '#2C2C2C', '#1A1A1A'
  ];

  @Builder
  customColorPicker() {
    Stack() {
      // 遮罩
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor($r('app.color.mask_bg'))
        .onClick(() => { this.showCustomColorPicker = false; })

      // 底部卡片
      Column() {
        Text('自定义背景色')
          .fontSize(16)
          .fontWeight(FontWeight.Bold)
          .fontColor(this.effectiveTextColor())
          .width('100%')
          .textAlign(TextAlign.Center)
          .padding({ top: 16, bottom: 12 })

        // 当前色预览
        Row({ space: 12 }) {
          Row()
            .width(48)
            .height(48)
            .borderRadius(24)
            .backgroundColor(this.customColorHex())
            .border({ width: 1, color: $r('app.color.divider_color') })
          Column({ space: 4 }) {
            Text(this.customColorHex().toUpperCase())
              .fontSize(14)
              .fontColor(this.effectiveTextColor())
            Text(`R ${Math.round(this.customColorR)}  G ${Math.round(this.customColorG)}  B ${Math.round(this.customColorB)}`)
              .fontSize(11)
              .fontColor(this.effectiveTextColor())
              .opacity(0.6)
          }
          .alignItems(HorizontalAlign.Start)
        }
        .width('100%')
        .padding({ left: 20, right: 20, bottom: 12 })
        .justifyContent(FlexAlign.Center)

        // 预设色板
        Text('预设')
          .fontSize(13)
          .fontColor(this.effectiveTextColor())
          .opacity(0.7)
          .width('100%')
          .padding({ left: 20, bottom: 8 })
        Flex({ wrap: FlexWrap.Wrap }) {
          ForEach(ReaderPage.CUSTOM_COLOR_PRESETS, (color: string) => {
            Row()
              .width(36)
              .height(36)
              .borderRadius(18)
              .backgroundColor(color)
              .border({ width: this.customColorHex().toUpperCase() === color.toUpperCase() ? 3 : 1,
                color: this.customColorHex().toUpperCase() === color.toUpperCase()
                  ? $r('app.color.primary_color') : $r('app.color.divider_color') })
              .margin(6)
              .onClick(() => {
                const hex = color.replace('#', '');
                this.customColorR = parseInt(hex.substring(0, 2), 16);
                this.customColorG = parseInt(hex.substring(2, 4), 16);
                this.customColorB = parseInt(hex.substring(4, 6), 16);
              })
          }, (color: string) => color)
        }
        .width('100%')
        .padding({ left: 14, right: 14, bottom: 12 })

        // RGB 滑块
        this.colorSliderRow('R', this.customColorR, (v: number) => { this.customColorR = v; }, '#FF6B6B')
        this.colorSliderRow('G', this.customColorG, (v: number) => { this.customColorG = v; }, '#6BFF6B')
        this.colorSliderRow('B', this.customColorB, (v: number) => { this.customColorB = v; }, '#6B6BFF')

        // 操作按钮
        Row({ space: 12 }) {
          Text('取消')
            .fontSize(15)
            .fontColor(this.effectiveTextColor())
            .layoutWeight(1)
            .textAlign(TextAlign.Center)
            .padding({ top: 12, bottom: 12 })
            .borderRadius(22)
            .backgroundColor($r('app.color.group_bg_normal'))
            .onClick(() => { this.showCustomColorPicker = false; })
          Text('应用')
            .fontSize(15)
            .fontColor(Color.White)
            .fontWeight(FontWeight.Bold)
            .layoutWeight(1)
            .textAlign(TextAlign.Center)
            .padding({ top: 12, bottom: 12 })
            .borderRadius(22)
            .backgroundColor($r('app.color.primary_color'))
            .onClick(() => {
              this.updateSettings({
                bgTheme: BgTheme.CUSTOM,
                customBgColor: this.customColorHex()
              });
              this.saveSettingsOnly();
              this.updateSystemBarColor();
              this.showCustomColorPicker = false;
            })
        }
        .width('100%')
        .padding({ left: 20, right: 20, top: 12, bottom: 20 + Math.max(28, this.navBarHeight) })
      }
      .width('100%')
      .backgroundColor(this.effectiveToolbarBg())
      .border({ width: { top: 0.5 }, color: $r('app.color.divider_color') })
      .borderRadius({ topLeft: 16, topRight: 16 })
      .position({ x: 0, y: '100%' })
      .translate({ y: '-100%' })
      .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.BOTTOM])
    }
    .width('100%')
    .height('100%')
    .transition(TransitionEffect.OPACITY.animation({ duration: 250, curve: Curve.EaseOut }))
  }

  @Builder
  colorSliderRow(label: string, value: number, onChange: (v: number) => void, trackColor: ResourceColor) {
    Row({ space: 10 }) {
      Text(label)
        .fontSize(14)
        .fontColor(this.effectiveTextColor())
        .width(16)
      Slider({
        value: value,
        min: 0,
        max: 255,
        step: 1,
        style: SliderStyle.OutSet
      })
        .layoutWeight(1)
        .selectedColor(trackColor)
        .trackColor($r('app.color.divider_color'))
        .onChange((val: number, mode: SliderChangeMode) => {
          if (mode === SliderChangeMode.Moving || mode === SliderChangeMode.Click) {
            onChange(val);
          }
        })
      Text(`${Math.round(value)}`)
        .fontSize(13)
        .fontColor(this.effectiveTextColor())
        .width(32)
        .textAlign(TextAlign.Center)
    }
    .width('100%')
    .padding({ left: 20, right: 20, top: 4, bottom: 4 })
    .alignItems(VerticalAlign.Center)
  }

  @Builder
  // 翻页模式切换：保持当前阅读位置（章节 + 段落），不回章节开头
  flipModeBtn(label: string, mode: FlipMode) {
    Text(label)
      .fontSize(14)
      .fontColor(this.settings.flipMode === mode
        ? Color.White : this.effectiveTextColor())
      .padding({ left: 16, right: 16, top: 8, bottom: 8 })
      .borderRadius(16)
      .backgroundColor(this.settings.flipMode === mode
        ? $r('app.color.primary_color') : $r('app.color.group_bg_normal'))
      .onClick((): void => {
        if (this.settings.flipMode === mode) return;
        this.switchFlipMode(mode);
      })
  }

  /**
   * 切换翻页模式并保持当前阅读位置
   * 策略：记录切换前当前页/视图的第一段文本前20字 + 段落索引，
   * 切换后用文本匹配定位到包含该文本的页面/位置
   * 避免百分比估算不准导致跳章节或位置偏差大
   */
  private switchFlipMode(mode: FlipMode): void {
    const keepChapter = this.currentChapterIndex;
    // 记录当前位置的"文本指纹"：第一段的前20字 + 段落索引
    let matchText = '';
    let matchParaIdx = -1;
    if (this.settings.flipMode === FlipMode.SIMULATION && this.simPages.length > 0) {
      const page = this.simPages[this.currentSimPageIndex];
      if (page && page.items.length > 0) {
        const firstItem = page.items[0];
        // 去掉段首缩进的全角空格，取前20字作为匹配指纹
        matchText = firstItem.text.replace(/^　+/, '').substring(0, 20);
        matchParaIdx = firstItem.paragraphIndex;
      }
    } else if (this.settings.flipMode === FlipMode.SLIDE) {
      // SLIDE 模式用 lastViewedParagraphIdx 获取段落文本
      if (this.lastViewedChapterIdx === keepChapter && this.lastViewedParagraphIdx >= 0) {
        matchParaIdx = this.lastViewedParagraphIdx;
        const chapterContent = this.loadChapterContent(keepChapter);
        if (chapterContent) {
          const paragraphs = this.extractParagraphs(chapterContent);
          if (matchParaIdx < paragraphs.length) {
            matchText = paragraphs[matchParaIdx].substring(0, 20);
          }
        }
      }
    }

    this.updateSettings({ flipMode: mode });

    if (mode === FlipMode.SIMULATION && this.chapters.length > 0) {
      // 切到仿真：重建分页，用文本匹配定位页面
      // 跳过 rebuildSimPagesFromBuilt 的位置重置，由这里统一设置 currentSimPageIndex
      this.skipPositionReset = true;
      this.builtChapters.clear();
      this.chapterFirstPageIdx.clear();
      this.simPages = [];
      this.ensureChaptersInWindow(keepChapter);
      this.skipPositionReset = false;
      const chapterFirstPage = this.chapterFirstPageIdx.get(keepChapter) ?? 0;
      let targetPage = chapterFirstPage;
      // 从章节首页往后找，定位到包含 matchText 或 matchParaIdx 的页面
      if (matchText.length > 0 || matchParaIdx >= 0) {
        for (let i = chapterFirstPage; i < this.simPages.length; i++) {
          const page = this.simPages[i];
          if (page.chapterIndex !== keepChapter) break;
          // 优先用段落索引匹配
          if (matchParaIdx >= 0) {
            const hasPara = page.items.some(item => item.paragraphIndex === matchParaIdx);
            if (hasPara) {
              targetPage = i;
              break;
            }
            // 当前页所有段落都 < matchParaIdx，继续往后找
            const lastPara = page.items[page.items.length - 1].paragraphIndex;
            if (lastPara >= matchParaIdx) {
              targetPage = i;
              break;
            }
          } else if (matchText.length > 0) {
            // 用文本匹配
            const hasText = page.items.some(item =>
              item.text.replace(/^　+/, '').startsWith(matchText.substring(0, 10)));
            if (hasText) {
              targetPage = i;
              break;
            }
          }
        }
      }
      this.currentSimPageIndex = targetPage;
      this.slideScrollY = 0;
    } else if (mode === FlipMode.SLIDE) {
      // 切到瀑布流：滚动到当前章节（List 以章节为粒度，无法精确到段落）
      // 但保持在同一章，用户可以快速找到位置
      this.pendingTimerId = setTimeout(() => {
        try {
          this.listScroller.scrollToIndex(keepChapter);
        } catch (e) {
          // 忽略
        }
      }, 100);
    }
    this.saveSettingsOnly();
  }

  @Builder
  loadingView() {
    Column() {
      Text('正在加载...')
        .fontSize(16)
        .fontColor($r('app.color.text_secondary'))
    }
    .width('100%')
    .height('100%')
    .justifyContent(FlexAlign.Center)
    .alignItems(HorizontalAlign.Center)
    .backgroundColor(this.effectiveBgColor())
  }

  @Builder
  errorView() {
    Column({ space: 20 }) {
      Text(this.loadError)
        .fontSize(16)
        .fontColor($r('app.color.text_secondary'))
        .textAlign(TextAlign.Center)
        .maxLines(4)
      Text('返回书架')
        .fontSize(15)
        .fontColor(Color.White)
        .fontWeight(FontWeight.Bold)
        .padding({ left: 32, right: 32, top: 12, bottom: 12 })
        .borderRadius(22)
        .backgroundColor($r('app.color.primary_color'))
        .onClick((): void => { this.backToHome(); })
    }
    .width('100%')
    .height('100%')
    .justifyContent(FlexAlign.Center)
    .alignItems(HorizontalAlign.Center)
    .backgroundColor(this.effectiveBgColor())
  }

  /**
   * 统一返回入口：接续启动时路由栈只有 ReaderPage，router.back() 会退出应用，
   * 需用 replaceUrl 跳到 Index；普通进入则正常 back
   * 退出前先设置 isExiting=true 清空章节名，避免 pageTransition 退出动画期间闪现
   */
  private backToHome(): void {
    this.isExiting = true;
    // 延迟一帧让 UI 更新（章节名清空）后再触发返回，避免动画期间闪现
    setTimeout(() => {
      if (this.isContinueLaunch) {
        router.replaceUrl({ url: 'pages/Index' });
      } else {
        router.back();
      }
    }, 16);
  }

  // ========== 计算属性 ==========

  private effectiveBgColor(): ResourceColor {
    if (this.settings.nightMode) {
      return $r('app.color.reader_bg_night');
    }
    if (this.settings.bgTheme === BgTheme.CUSTOM) {
      return this.settings.customBgColor;
    }
    return getThemeColors(this.settings.bgTheme).background;
  }

  /**
   * 根据背景色亮度自动计算文字颜色（深色背景用浅色文字，浅色背景用深色文字）
   * 亮度公式：0.299*R + 0.587*G + 0.114*B（加权亮度）
   * 阈值 0.5：> 0.5 算浅色背景用深色文字，<= 0.5 算深色背景用浅色文字
   */
  private autoTextColorForBg(bgHex: string): string {
    const hex = bgHex.replace('#', '');
    if (hex.length < 6) return '#333333';
    const r = parseInt(hex.substring(0, 2), 16) / 255;
    const g = parseInt(hex.substring(2, 4), 16) / 255;
    const b = parseInt(hex.substring(4, 6), 16) / 255;
    const luminance = 0.299 * r + 0.587 * g + 0.114 * b;
    return luminance > 0.5 ? '#333333' : '#D0D0D0';
  }

  // Bug3: 更新系统状态栏内容颜色（文字颜色）
  // 关键修复：状态栏背景色设为透明，让组件背景色通过 expandSafeArea 覆盖状态栏区域
  // 这样状态栏背景色与组件背景色完全同步，不会闪烁
  // 只需设置状态栏文字颜色（夜间白色，日间黑色）
  // 关键修复：aboutToAppear 中 window.getLastWindow 是异步的，onPageShow 调用时 win 可能为 null
  // 需在 win 为 null 时主动获取一次，确保状态栏颜色一定能设置成功（避免顶部白色）
  private async updateSystemBarColor(): Promise<void> {
    try {
      if (!this.win) {
        this.win = await window.getLastWindow(this.ctx);
      }
      const isNight = this.settings.nightMode;
      await this.win.setWindowSystemBarProperties({
        // 状态栏背景色设为透明，让组件背景色通过 expandSafeArea 覆盖
        // 避免状态栏颜色与组件背景色变化不同步导致闪烁
        statusBarColor: '#00000000',
        statusBarContentColor: isNight ? '#FFFFFF' : '#000000',
        navigationBarColor: '#00000000',
        navigationBarContentColor: isNight ? '#FFFFFF' : '#000000'
      });
    } catch (e) {
      // 忽略
    }
  }

  private effectiveTextColor(): ResourceColor {
    if (this.settings.nightMode) {
      return $r('app.color.reader_text_night');
    }
    if (this.settings.bgTheme === BgTheme.CUSTOM) {
      return this.autoTextColorForBg(this.settings.customBgColor);
    }
    return getThemeColors(this.settings.bgTheme).textColor;
  }

  // 工具栏/卡片背景色：跟随阅读主题，带半透明
  // Bug3修复：工具栏/顶部/底部背景色与正文背景完全统一（纯色，不用半透明）
  private effectiveToolbarBg(): ResourceColor {
    return this.effectiveBgColor();
  }

  private currentChapterTitle(): string {
    if (this.chapters.length > 0 && this.currentChapterIndex < this.chapters.length) {
      return this.chapters[this.currentChapterIndex].title;
    }
    return '';
  }

  /**
   * 阅读进度百分比（保留2位小数）
   * 仿真模式：当前页在当前章节内的进度 + 章节进度，综合计算
   * 瀑布流模式：当前章节 / 总章节数
   */
  private readPercent(): number {
    if (this.chapters.length === 0) return 0;
    if (this.settings.flipMode === FlipMode.SIMULATION && this.simPages.length > 0) {
      // 仿真模式：当前章节进度 + 当前页在章节内的进度
      const chapterFirstPage = this.chapterFirstPageIdx.get(this.currentChapterIndex) ?? 0;
      let chapterPageCount = 0;
      for (let i = chapterFirstPage; i < this.simPages.length; i++) {
        if (this.simPages[i].chapterIndex !== this.currentChapterIndex) break;
        chapterPageCount++;
      }
      const pageOffsetInChapter = this.currentSimPageIndex - chapterFirstPage;
      const chapterProgress = chapterPageCount > 0
        ? pageOffsetInChapter / chapterPageCount : 0;
      // 综合进度 = (当前章节 + 章节内进度) / 总章节
      const overall = ((this.currentChapterIndex + chapterProgress) / this.chapters.length) * 100;
      return Math.round(overall * 100) / 100;
    }
    // 瀑布流模式按章节计算
    const slidePercent = ((this.currentChapterIndex + 1) / this.chapters.length) * 100;
    return Math.round(slidePercent * 100) / 100;
  }

  private fontValue(): string {
    switch (this.settings.fontFamily) {
      case FontFamily.HEITI: return 'sans-serif';
      case FontFamily.SONGTI: return 'serif';
      case FontFamily.KAITI: return 'cursive';
      case FontFamily.MONO: return 'monospace';
      default: return 'HarmonyOS Sans';
    }
  }

  /**
   * 将原始文本格式化为段落列表（纯数据，不加缩进字符，缩进由 textIndent 渲染）
   * TXT小说段落规则：
   * - 空行分段
   * - 行首有缩进（全角空格/半角空格/Tab）则视为新段落开始
   * - 无缩进行是上一段的延续（硬换行），合并到上一段
   * 返回格式：纯文本数组，首行缩进由 SimPageView.textIndent 实现
   */
  private extractParagraphs(text: string): string[] {
    if (!text || text.length === 0) return [];
    const rawLines = text.split('\n');
    const paragraphs: string[] = [];
    let current = '';

    const isIndented = (ln: string): boolean => {
      if (ln.length === 0) return false;
      const ch = ln[0];
      return ch === '　' || ch === ' ' || ch === '\t';
    };

    for (const raw of rawLines) {
      const trimmed = raw.trim();
      if (trimmed.length === 0) {
        if (current.length > 0) {
          paragraphs.push(current);
          current = '';
        }
        continue;
      }
      if (isIndented(raw)) {
        if (current.length > 0) {
          paragraphs.push(current);
        }
        current = trimmed;
      } else {
        current += trimmed;
      }
    }
    if (current.length > 0) {
      paragraphs.push(current);
    }
    return paragraphs;
  }

  // ========== 核心方法 ==========

  // 从全文缓存中按偏移量取章节内容
  // Bug4: 去掉首行重复的章节标题
  // Bug6: 过滤正文中连续出现的标题行（有些文本标题会连续出现2-3次）
  private loadChapterContent(index: number): string {
    // 先查缓存（LRU：命中时移到末尾，标记为最近使用）
    const cached = this.chapterRawCache.get(index);
    if (cached !== undefined) {
      this.chapterRawCache.delete(index);
      this.chapterRawCache.set(index, cached);
      return cached;
    }
    if (index < 0 || index >= this.chapters.length) {
      return '';
    }
    const chapter = this.chapters[index];
    let content = this.fullContent.substring(chapter.startOffset, chapter.endOffset);

    const lines = content.split('\n');
    const result: string[] = [];

    for (let i = 0; i < lines.length; i++) {
      const line = lines[i].trim();
      if (line === chapter.title.trim()) {
        continue;
      }
      if (line.length <= 80 && isChapterTitle(line) && ChapterParserService.isDuplicateTitle(chapter.title, extractChapterTitle(line))) {
        continue;
      }
      result.push(lines[i]);
    }

    const finalResult = result.join('\n');
    // 加载完成后存入缓存
    this.chapterRawCache.set(index, finalResult);
    // LRU 淘汰
    if (this.chapterRawCache.size > ReaderPage.CACHE_LIMIT) {
      const iter = this.chapterRawCache.keys();
      const first = iter.next();
      if (!first.done) {
        this.chapterRawCache.delete(first.value as number);
      }
    }
    return finalResult;
  }

  // 点击分区检测
  // Bug2: 呼出工具栏后再次点击中间应隐藏（showToolbar ? 优先关闭 : 正常分区）
  // Bug5: 上下翻页点击方向修正——点击下方看后面内容（向上滚动半屏），点击上方看前面（向下滚动半屏）
  private onContentClick(x: number, y: number): void {
    // 若工具栏/目录/设置已显示，点击中间区域优先关闭
    if (this.showToolbar || this.showChapterSheet || this.showSettingsSheet) {
      if (this.settings.flipMode === FlipMode.SLIDE) {
        const height = px2vp(display.getDefaultDisplaySync().height);
        if (y >= height / 3 && y <= height * 2 / 3) {
          this.showToolbar = false;
          this.showChapterSheet = false;
          this.showSettingsSheet = false;
          return;
        }
      } else {
        const width = px2vp(display.getDefaultDisplaySync().width);
        if (x >= width / 3 && x <= width * 2 / 3) {
          this.showToolbar = false;
          this.showChapterSheet = false;
          this.showSettingsSheet = false;
          return;
        }
      }
    }

    if (this.settings.flipMode === FlipMode.SLIDE) {
      // 瀑布流模式：上/中/下 三分屏
      const height = px2vp(display.getDefaultDisplaySync().height);
      const halfScreen = height / 2;
      if (y < height / 3) {
        // 点击上方：向下滚动半屏（看前面内容，文字向下飘）
        this.scrollContent(halfScreen);
      } else if (y > height * 2 / 3) {
        // 点击下方：向上滚动半屏（看后面内容，文字向上飘）
        this.scrollContent(-halfScreen);
      } else {
        this.showToolbar = !this.showToolbar;
      }
    } else {
      // 仿真模式：左/中/右 三分屏（左=上一页，右=下一页，中=呼出工具栏）
      const width = px2vp(display.getDefaultDisplaySync().width);
      if (x < width / 3) {
        this.prevPage();
      } else if (x > width * 2 / 3) {
        this.nextPage();
      } else {
        this.showToolbar = !this.showToolbar;
      }
    }
  }

  private scrollContent(delta: number): void {
    if (this.settings.flipMode === FlipMode.SLIDE) {
      this.listScroller.scrollBy(0, delta);
    }
  }

  // ========== 仿真翻页分页逻辑（基于 MeasureText 真实测量） ==========

  private calcContentHeight(): number {
    return Math.max(300, this.contentAreaHeight);
  }

  /**
   * 用 MeasureText.measureTextSize 测量文本在指定宽度内的高度
   * 注意：MeasureText 返回值单位为 px，必须用 px2vp 转为 vp
   * 关键修复：必须传入 fontFamily，否则测量使用系统默认字体，
   * 与 SimPageView/Text 组件实际渲染字体不一致 → 分页不准
   *
   * 参数：
   * - includeSafetyMargin: 是否包含安全余量。默认 true 用于最终 partH 测量；
   *   findFitOffset 二分查找时传 false，避免余量叠加导致分页少塞字（留白）
   */
  private measureTextHeight(text: string, constraintWidth: number, fontSize: number,
                            lineHeight: number, fontWeight: FontWeight = FontWeight.Normal,
                            fontFamily: string = this.fontValue(),
                            includeSafetyMargin: boolean = true): number {
    try {
      const size = MeasureText.measureTextSize({
        textContent: text,
        fontSize: `${fontSize}fp`,
        fontWeight: fontWeight,
        lineHeight: `${lineHeight}fp`,
        constraintWidth: `${constraintWidth}vp`,
        fontFamily: fontFamily,
        textAlign: TextAlign.Start
      });
      const h = px2vp(size.height as number);
      // 安全余量：+2vp 防浮点精度误差 + 渲染抗锯齿导致 clip 裁断
      // 仅在最终 partH 测量时加，二分查找时不加（避免少塞字留白）
      return includeSafetyMargin ? h + 2 : h;
    } catch (e) {
      // 测量失败兜底：用字号估算
      const lines = Math.max(1, Math.ceil(text.length / Math.floor(constraintWidth / fontSize)));
      return includeSafetyMargin ? lines * lineHeight + 2 : lines * lineHeight;
    }
  }

  /**
   * 二分查找：在 text 中找出最大偏移 k，使 text.substring(0, k) 在 constraintWidth 内的高度 ≤ maxH
   * 关键：二分查找时不加安全余量（includeSafetyMargin=false），
   * 避免余量叠加导致 findFitOffset 实际返回偏小（分页少塞字留白）
   * 安全余量由最终 partH 测量时加（partH 会与 availH 比较，若超出会逐步减少 realOffset）
   *
   * @param text      原文本
   * @param maxH      允许的最大高度（vp）
   * @param cWidth    约束宽度（vp）
   * @param fontSize  字号 fp
   * @param lineHeight 行高 fp
   * @return 偏移量 [0, text.length]
   */
  private findFitOffset(text: string, maxH: number, cWidth: number,
                        fontSize: number, lineHeight: number): number {
    if (text.length === 0) return 0;
    // 先测整段，如果整段都能放下直接返回（不加余量）
    const fullH = this.measureTextHeight(text, cWidth, fontSize, lineHeight,
      FontWeight.Normal, this.fontValue(), false);
    if (fullH <= maxH) return text.length;

    let left = 0;
    let right = text.length;
    // 二分最多 ~14 次（log2(10000)）
    while (right - left > 1) {
      const mid = left + Math.floor((right - left) / 2);
      const partH = this.measureTextHeight(text.substring(0, mid), cWidth, fontSize, lineHeight,
        FontWeight.Normal, this.fontValue(), false);
      if (partH > maxH) {
        right = mid;
      } else {
        left = mid;
      }
    }
    return left;
  }

  /**
   * 在断点附近找合规中文断点（只向前找，不向后，避免超出测量范围）
   * 之前用 BreakIterator.following 可能返回 > estimateOffset 的断点，
   * 导致 displayText 比测量文本更长，渲染高度超过 maxH 被截断
   */
  private adjustToBreakPoint(text: string, estimateOffset: number): number {
    if (estimateOffset <= 0 || estimateOffset >= text.length) return estimateOffset;
    try {
      const breaker = I18n.getLineInstance('zh-CN');
      breaker.setLineBreakText(text);
      // 只向前找（previous），确保返回值 <= estimateOffset
      breaker.following(estimateOffset);
      breaker.previous();
      const before = breaker.current();
      // before 是 estimateOffset 之前或等于的断点
      if (before > 0 && before <= estimateOffset) return before;
      return estimateOffset;
    } catch (e) {
      return estimateOffset;
    }
  }

  /**
   * 构建一章的分页数据（基于真实测量，彻底解决文字裁断）
   *
   * 算法：
   * 1. 测量章节标题高度，从首页可用高度里扣除
   * 2. 逐段二分查找断点：在剩余空间内能放下多少字
   * 3. 用 BreakIterator 调整断点到合规中文断点
   * 4. 段间距：用实际行高作为段距
   */
  private buildChapterPages(chapterIndex: number): SimPage[] {
    const chapter = this.chapters[chapterIndex];
    const rawContent = this.loadChapterContent(chapterIndex);
    const paragraphs = this.extractParagraphs(rawContent);
    const pages: SimPage[] = [];

    if (paragraphs.length === 0) {
      pages.push({
        chapterIndex,
        pageIndex: 0,
        isChapterStart: true,
        title: chapter.title,
        items: [{ text: '（本章无内容）', paragraphIndex: 0 }]
      });
      return pages;
    }

    // 内容区尺寸（vp）
    const contentW = Math.max(200, this.contentAreaWidth - this.settings.sideMargin * 2);
    const contentH = Math.max(200, this.calcContentHeight());
    const fs = this.settings.fontSize;
    // 行高公式必须与 SimPageView 渲染一致：
    //   渲染总行高 = 默认行高(fs*1.15) + lineSpacing API 额外间距(fs*(ls-1))
    //   测量 lineHeight 参数 = 总行高（不是额外间距）
    // 之前用 *0.3 系数导致测量 < 渲染，分页塞太多被 clip 裁断
    const lineH = fs * 1.15 + fs * Math.max(0, this.settings.lineSpacing - 1);
    // 段间距（与渲染时 margin-top: fontSize*0.7 一致）
    const paraGapH = this.settings.paraSpacing ? Math.round(fs * 0.7) : 0;
    // 首页标题高度：与 SimPageView 渲染一致
    //   fontSize 20 Bold + padding top/bottom 各 12 + 底部 6vp 间隔
    //   实际标题高度用 MeasureText 测量（fontWeight=Bold）
    const titleFontSize = 20;
    const titleLineH = titleFontSize * 1.2;  // 标题未设 lineHeight，默认约 1.2 倍
    // 标题测量不加安全余量（标题不参与二分查找，余量在 firstPageAvailH 中体现）
    const measuredTitleH = this.measureTextHeight(chapter.title, contentW, titleFontSize,
      titleLineH, FontWeight.Bold, this.fontValue(), false);
    const titleH = Math.max(titleLineH, measuredTitleH) + 24;  // padding 12*2=24
    // 非首页顶部仅有 6vp 间隔
    const nonFirstTopH = 6;
    // 内容区底部预留 6vp padding
    const bottomPadding = 6;

    const firstPageAvailH = contentH - titleH - bottomPadding;
    const normalPageAvailH = contentH - nonFirstTopH - bottomPadding;

    const pageItems: SimPageItem[][] = [];
    let currentItems: SimPageItem[] = [];
    let usedH = 0;
    let isFirstPage = true;

    const flushPage = (): void => {
      if (currentItems.length > 0) {
        pageItems.push([...currentItems]);
        currentItems = [];
        usedH = 0;
        isFirstPage = false;
      }
    };

    // 段首缩进前缀：两个全角空格（U+3000），MeasureText 会自然测量其宽度
    const INDENT = '　　';

    for (let pi = 0; pi < paragraphs.length; pi++) {
      let remaining = paragraphs[pi];
      let isParaStart = true;  // 段落的第一个分片（加"　　"前缀）

      while (remaining.length > 0) {
        const pageAvailH = isFirstPage ? firstPageAvailH : normalPageAvailH;
        const availH = pageAvailH - usedH;
        const lastItem = currentItems.length > 0 ? currentItems[currentItems.length - 1] : null;
        const needGap = lastItem !== null && lastItem.paragraphIndex !== pi && this.settings.paraSpacing;
        const minH = lineH + (needGap ? paraGapH : 0);
        if (availH <= minH) {
          flushPage();
          continue;
        }

        // 预留 1 行安全余量：避免最后一行刚好触底被 clip 裁断
        // 这是"最后一行只有一个字被截断"的根因 - 测量高度刚好 = maxH 时渲染会溢出
        const safeMargin = lineH * 0.5;
        const maxH = availH - (needGap ? paraGapH : 0) - safeMargin;
        if (maxH < lineH) {
          flushPage();
          continue;
        }

        // 测量文本：首片加"　　"前缀（缩进空格成为文本一部分），统一用全宽 contentW
        const textToMeasure = isParaStart ? INDENT + remaining : remaining;
        let offset = this.findFitOffset(textToMeasure, maxH, contentW, fs, lineH);
        if (offset <= 0) {
          flushPage();
          continue;
        }
        // 如果是首片，offset 包含了"　　"两个字符的宽度，实际截取 remaining 要减去2
        let realOffset = isParaStart ? offset - INDENT.length : offset;
        // 如果连缩进+1个字都放不下，翻页
        if (realOffset <= 0) {
          flushPage();
          continue;
        }
        realOffset = this.adjustToBreakPoint(remaining, realOffset);
        if (realOffset <= 0) realOffset = 1;

        const partRaw = remaining.substring(0, realOffset);
        const displayText = isParaStart ? INDENT + partRaw : partRaw;
        // 调整断点后重新测量实际高度，防止 adjustToBreakPoint 引入误差
        let partH = this.measureTextHeight(displayText, contentW, fs, lineH);
        // 安全兜底：如果调整后高度超过 availH，逐步减少 realOffset 直到能放下
        let safetyCount = 0;
        while (partH + (needGap ? paraGapH : 0) > availH && realOffset > 1 && safetyCount < 20) {
          realOffset = Math.max(1, Math.floor(realOffset * 0.8));
          const newPartRaw = remaining.substring(0, realOffset);
          const newDisplayText = isParaStart ? INDENT + newPartRaw : newPartRaw;
          partH = this.measureTextHeight(newDisplayText, contentW, fs, lineH);
          safetyCount++;
        }
        // 重新计算 displayText（realOffset 可能已调整）
        const finalPartRaw = remaining.substring(0, realOffset);
        const finalDisplayText = isParaStart ? INDENT + finalPartRaw : finalPartRaw;

        currentItems.push({ text: finalDisplayText, paragraphIndex: pi });
        usedH += partH + (needGap ? paraGapH : 0);
        remaining = remaining.substring(realOffset);
        isParaStart = false;

        // 剩余空间不足 1 行时换页
        if (pageAvailH - usedH < lineH) {
          flushPage();
        }
      }
    }
    flushPage();

    for (let i = 0; i < pageItems.length; i++) {
      pages.push({
        chapterIndex,
        pageIndex: i,
        isChapterStart: i === 0,
        title: chapter.title,
        items: pageItems[i]
      });
    }
    hilog.info(0x0001, 'ZhiXin', 'buildChapterPages ch=%{public}d pages=%{public}d fs=%{public}d lineH=%{public}f contentW=%{public}f firstAvail=%{public}f normalAvail=%{public}f',
      chapterIndex, pages.length, fs, lineH, contentW, firstPageAvailH, normalPageAvailH);
    return pages;
  }

  /**
   * 滑动窗口加载：始终只保留 [center-2, center+2] 共5章的分页数据
   * 超出范围的章节从 builtChapters 中移除，simPages 只保留窗口内章节
   */
  private readonly WINDOW_RADIUS: number = 2;

  private ensureChaptersInWindow(centerChapter: number): void {
    if (this.chapters.length === 0) return;
    const start = Math.max(0, centerChapter - this.WINDOW_RADIUS);
    const end = Math.min(this.chapters.length - 1, centerChapter + this.WINDOW_RADIUS);

    let changed = false;
    for (let i = start; i <= end; i++) {
      if (!this.builtChapters.has(i)) {
        this.builtChapters.add(i);
        changed = true;
      }
    }
    const toRemove: number[] = [];
    this.builtChapters.forEach((idx: number) => {
      if (idx < start || idx > end) toRemove.push(idx);
    });
    for (const idx of toRemove) {
      this.builtChapters.delete(idx);
      this.chapterRawCache.delete(idx);
      changed = true;
    }

    if (changed) this.rebuildSimPagesFromBuilt();
  }

  /**
   * 重建已构建章节的仿真分页（容器尺寸变化时调用）
   */
  private rebuildAllSimPages(): void {
    this.rebuildSimPagesFromBuilt();
  }

  /** 设置变化时重建分页 */
  private rebuildPagesOnSettingChange(): void {
    if (this.settings.flipMode === FlipMode.SIMULATION && this.chapters.length > 0) {
      this.builtChapters.clear();
      this.chapterFirstPageIdx.clear();
      this.simPages = [];
      this.ensureChaptersInWindow(this.currentChapterIndex);
      this.currentSimPageIndex = this.findSimPageIndexByChapter(this.currentChapterIndex);
    }
  }

  /**
   * 增量加载：根据已构建章节集合全量重建 simPages
   * 重建后保持当前页位置（基于章节索引和页内索引重新定位）
   */
  private rebuildSimPagesFromBuilt(): void {
    const sortedChapters = Array.from(this.builtChapters).sort((a: number, b: number) => a - b);
    const newPages: SimPage[] = [];
    const newOffsets = new Map<number, number>();
    const newPageCount = new Map<number, number>();

    // 记录重建前的当前页位置
    const hasOldPage = this.simPages.length > 0
      && this.currentSimPageIndex >= 0
      && this.currentSimPageIndex < this.simPages.length;
    const oldCurrentChapter = hasOldPage
      ? this.simPages[this.currentSimPageIndex].chapterIndex
      : this.currentChapterIndex;
    const oldPageIdxInChapter = hasOldPage
      ? this.simPages[this.currentSimPageIndex].pageIndex
      : 0;

    for (const chIdx of sortedChapters) {
      newOffsets.set(chIdx, newPages.length);
      const chapterPages = this.buildChapterPages(chIdx);
      newPageCount.set(chIdx, chapterPages.length);
      newPages.push(...chapterPages);
    }

    this.simPages = newPages;
    this.chapterFirstPageIdx = newOffsets;

    // 字体/翻页切换时由调用方自己用文本匹配定位，跳过这里的位置重置
    // 避免 Swiper 响应两次 currentSimPageIndex 变化（先章节首页再目标页）导致最终停在章节首页
    if (this.skipPositionReset) {
      return;
    }

    // 重新定位到原来的页
    const chapterStart = newOffsets.get(oldCurrentChapter);
    if (chapterStart !== undefined) {
      const maxIdx = Math.max(0, (newPageCount.get(oldCurrentChapter) ?? 1) - 1);
      const newIdx = chapterStart + Math.min(oldPageIdxInChapter, maxIdx);
      this.currentSimPageIndex = Math.min(newIdx, newPages.length - 1);
    } else {
      // 当前章节未被构建（理论上不会发生），定位到第一章
      this.currentSimPageIndex = 0;
    }
  }

  /**
   * 根据章节索引找到该章在 simPages 中的第一页索引
   * 若章节未构建，先触发增量构建
   */
  private findSimPageIndexByChapter(chapterIndex: number): number {
    const offset = this.chapterFirstPageIdx.get(chapterIndex);
    if (offset !== undefined) return offset;
    this.ensureChaptersInWindow(chapterIndex);
    return this.chapterFirstPageIdx.get(chapterIndex) ?? 0;
  }

  /**
   * 仿真翻页页码变化处理
   * 增量加载：翻页接近章节边界时预加载相邻章节
   */
  private onSimPageChange(pageIndex: number): void {
    if (pageIndex < 0 || pageIndex >= this.simPages.length) {
      return;
    }

    this.currentSimPageIndex = pageIndex;
    const newChapter = this.simPages[pageIndex].chapterIndex;
    if (newChapter !== this.currentChapterIndex) {
      this.currentChapterIndex = newChapter;
    }
    this.saveProgress();

    // 记录用户当前查看的段落（朗读恢复点）
    this.recordLastViewedParagraph();

    // 朗读中用户手动翻页：朗读跟随到新页（跳读模式）
    // 注意：TTS 自动翻页跟实时 ttsAutoFlipping=true，跳过此逻辑避免循环
    if (this.ttsAutoFlipping) {
      this.ttsAutoFlipping = false;
    } else if (this.showTtsBar && this.ttsState === TtsState.PLAYING) {
      const page = this.simPages[pageIndex];
      if (page && page.items.length > 0) {
        const newParaIdx = page.items[0].paragraphIndex;
        if (page.chapterIndex === this.ttsChapterIdx) {
          if (newParaIdx !== this.ttsParagraphIdx) {
            TtsService.getInstance().seekParagraph(newParaIdx);
          }
        } else {
          // 跨章节跳读
          this.startTtsForChapter(page.chapterIndex, newParaIdx);
        }
      }
    }

    // 滑动窗口：每次翻页都确保当前章节在窗口中心
    this.ensureChaptersInWindow(newChapter);
  }

  /**
   * 仿真模式下一页
   * 触发阴影动画，让翻页有原生丝滑感
   */
  private nextPage(): void {
    if (this.currentSimPageIndex < this.simPages.length - 1) {
      this.swiperController.changeIndex(this.currentSimPageIndex + 1);
    }
  }

  /**
   * 仿真模式上一页
   * 触发阴影动画，让翻页有原生丝滑感
   */
  private prevPage(): void {
    if (this.currentSimPageIndex > 0) {
      this.swiperController.changeIndex(this.currentSimPageIndex - 1);
    }
  }

  // Bug6修复：keepToolbar 参数控制是否保持功能区显示
  // 从目录跳转时 keepToolbar=false（关闭目录和工具栏），从上一章/下一章按钮跳转时 keepToolbar=true
  private seekChapter(index: number, keepToolbar: boolean = false): void {
    if (index < 0 || index >= this.chapters.length) {
      return;
    }
    this.currentChapterIndex = index;
    if (!keepToolbar) {
      this.showChapterSheet = false;
      this.showToolbar = false;
    }
    this.saveProgress();
    if (this.settings.flipMode === FlipMode.SLIDE) {
      this.listScroller.scrollToIndex(index);
    } else {
      // 增量加载：确保目标章节及其前后2章已构建
      this.ensureChaptersInWindow(index);
      const targetPageIndex = this.findSimPageIndexByChapter(index);
      this.currentSimPageIndex = targetPageIndex;
      this.swiperController.changeIndex(targetPageIndex);
    }
  }

  private filterChapters(text: string): void {
    if (text.length === 0) {
      this.filteredChapters = this.chapters;
    } else {
      const lower = text.toLowerCase();
      this.filteredChapters = this.chapters.filter((c: ChapterInfo) => {
        return c.title.toLowerCase().includes(lower);
      });
    }
  }

  private async toggleNightMode(): Promise<void> {
    this.updateSettings({ nightMode: !this.settings.nightMode });
    // 夜间模式只影响颜色，不影响分页布局，不重建 simPages 避免抖动
    await this.saveSettingsOnly();
    this.updateSystemBarColor();
  }

  /** 局部更新 settings 字段并触发重渲染 */
  private updateSettings(patch: Partial<ReaderSettings>): void {
    this.settings = {
      fontSize: patch.fontSize ?? this.settings.fontSize,
      lineSpacing: patch.lineSpacing ?? this.settings.lineSpacing,
      bgTheme: patch.bgTheme ?? this.settings.bgTheme,
      flipMode: patch.flipMode ?? this.settings.flipMode,
      nightMode: patch.nightMode ?? this.settings.nightMode,
      brightness: patch.brightness ?? this.settings.brightness,
      fontFamily: patch.fontFamily ?? this.settings.fontFamily,
      paraSpacing: patch.paraSpacing ?? this.settings.paraSpacing,
      sideMargin: patch.sideMargin ?? this.settings.sideMargin,
      customBgColor: patch.customBgColor ?? this.settings.customBgColor
    };
  }

  private async setBrightness(val: number): Promise<void> {
    this.updateSettings({ brightness: val });
    if (this.win) {
      try {
        await this.win.setWindowBrightness(val);
      } catch (e) {
        // 忽略
      }
    }
    // 亮度不影响分页布局，不重建 simPages 避免抖动
    await this.saveSettingsOnly();
  }

  /**
   * 仅保存设置到持久化，不重建分页
   * 用于不影响布局的属性变化：nightMode / bgTheme / brightness / fontFamily
   * 避免夜间模式/主题色切换时清空 simPages 重建导致工具栏大小、文字偏移抖动
   */
  private async saveSettingsOnly(): Promise<void> {
    try {
      await PreferencesService.getInstance().saveReaderSettings(this.settings);
    } catch (e) {
      Logger.error('ReaderPage', 'saveSettingsOnly failed: %{public}s', JSON.stringify(e));
    }
  }

  /**
   * 保存设置并重建分页（用于影响布局的属性变化：fontSize/lineSpacing/sideMargin/paraSpacing/flipMode）
   */
  private async saveSettings(): Promise<void> {
    try {
      await PreferencesService.getInstance().saveReaderSettings(this.settings);
      // 增量加载：字号/行距改变后需要重建所有已构建章节的分页
      if (this.settings.flipMode === FlipMode.SIMULATION && this.chapters.length > 0) {
        // 清空缓存，重新构建当前章节附近
        this.builtChapters.clear();
        this.chapterFirstPageIdx.clear();
        this.simPages = [];
        this.ensureChaptersInWindow(this.currentChapterIndex);
        this.currentSimPageIndex = this.findSimPageIndexByChapter(this.currentChapterIndex);
      }
    } catch (e) {
      Logger.error('ReaderPage', 'saveSettings failed: %{public}s', JSON.stringify(e));
    }
  }

  private async saveProgress(): Promise<void> {
    if (this.book.id.length === 0 || this.chapters.length === 0) {
      return;
    }
    const progress: ReadProgress = {
      bookId: this.book.id,
      chapterIndex: this.currentChapterIndex,
      charOffset: 0,
      scrollY: 0,
      percent: this.chapters.length > 0 ? this.currentChapterIndex / this.chapters.length : 0,
      updateTime: Date.now()
    };
    try {
      await PreferencesService.getInstance().saveProgress(progress);
      ContinueService.saveContext(this.book.id, this.currentChapterIndex, 0);
    } catch (e) {
      Logger.error('ReaderPage', 'saveProgress failed: %{public}s', JSON.stringify(e));
    }
  }

  private async saveProgressAndBack(): Promise<void> {
    await this.saveProgress();
    // 退出前同步累加阅读时长，避免 aboutToDisappear 的 async 调用未完成
    if (this.readingStartTs > 0) {
      const minutes = Math.floor((Date.now() - this.readingStartTs) / 60000);
      if (minutes >= 1) {
        try {
          await PreferencesService.getInstance().addReadingMinutes(minutes);
        } catch (e) { /* 忽略 */ }
      }
      this.readingStartTs = 0;
    }
    // 退出时不修改状态栏颜色和颜色模式：
    // 1. 状态栏保持透明，退出动画期间 ReaderPage 淡出自然露出 Index 背景，避免顶部色差
    // 2. 颜色模式恢复交给 aboutToDisappear，避免提前触发深色模式切换闪烁
    // 3. 状态栏颜色恢复交给 Index.onPageShow 的 resetSystemBarColor
    this.backToHome();
  }
}
