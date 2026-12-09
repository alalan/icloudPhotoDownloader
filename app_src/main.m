#import <Cocoa/Cocoa.h>
#import <Security/Security.h>

static NSString * const kKeychainService = @"com.local.icloud-photo-sync-ui";
static NSString * const kPrefAppleId = @"SavedAppleID";
static NSString * const kPrefChina = @"SavedChinaMainland";
static NSString * const kPrefRemember = @"SavedRememberLogin";
static NSString * const kPrefTargetDir = @"SavedTargetDir";
static NSString * const kPrefAllowLocal = @"SavedAllowLocal";

@interface AlbumItem : NSObject
@property (nonatomic, copy) NSString *name;
@property (nonatomic, assign) BOOL selected;
@end

@implementation AlbumItem
@end

@interface AppDelegate : NSObject <NSApplicationDelegate, NSTableViewDataSource, NSTableViewDelegate>

@property (nonatomic, strong) NSWindow *window;

// 登录区
@property (nonatomic, strong) NSTextField *appleIdField;
@property (nonatomic, strong) NSSecureTextField *passwordField;
@property (nonatomic, strong) NSButton *chinaCheck;
@property (nonatomic, strong) NSButton *rememberCheck;
@property (nonatomic, strong) NSButton *loginButton;
@property (nonatomic, strong) NSButton *logoutButton;
@property (nonatomic, strong) NSTextField *loginStatusLabel;

// 外接硬盘 & 筛选区
@property (nonatomic, strong) NSTextField *targetDirField;
@property (nonatomic, strong) NSButton *chooseDirButton;
@property (nonatomic, strong) NSTextField *diskSpaceLabel;
@property (nonatomic, strong) NSButton *allowLocalCheck;

@property (nonatomic, strong) NSButton *photosCheck;
@property (nonatomic, strong) NSButton *videosCheck;
@property (nonatomic, strong) NSButton *liveVideoCheck;

@property (nonatomic, strong) NSButton *dateFilterCheck;
@property (nonatomic, strong) NSDatePicker *dateFromPicker;
@property (nonatomic, strong) NSDatePicker *dateToPicker;

// 相册选择区
@property (nonatomic, strong) NSButton *syncAllCheck;
@property (nonatomic, strong) NSTableView *albumTableView;
@property (nonatomic, strong) NSButton *selectAllAlbumsButton;
@property (nonatomic, strong) NSButton *clearAlbumsButton;
@property (nonatomic, strong) NSMutableArray<AlbumItem *> *albums;

// 控制与进度区
@property (nonatomic, strong) NSButton *startButton;
@property (nonatomic, strong) NSButton *pauseButton;
@property (nonatomic, strong) NSButton *stopButton;
@property (nonatomic, strong) NSButton *openFolderButton;

@property (nonatomic, strong) NSProgressIndicator *fileProgress;
@property (nonatomic, strong) NSTextField *currentFileLabel;
@property (nonatomic, strong) NSTextField *statsLabel;
@property (nonatomic, strong) NSTextView *logTextView;

// 后端进程通信
@property (nonatomic, strong) NSTask *workerTask;
@property (nonatomic, strong) NSPipe *stdinPipe;
@property (nonatomic, strong) NSPipe *stdoutPipe;
@property (nonatomic, strong) NSMutableData *stdoutBuffer;

@property (nonatomic, assign) BOOL loggedIn;
@property (nonatomic, assign) BOOL autoLoginAttempted;
@property (nonatomic, copy) NSString *syncState; // @"idle", @"running", @"paused"

@end

@implementation AppDelegate

#pragma mark - macOS Keychain Helpers

- (void)savePasswordToKeychain:(NSString *)password forAccount:(NSString *)account {
    if (account.length == 0 || password.length == 0) return;
    [self deletePasswordFromKeychainForAccount:account];

    NSData *pwdData = [password dataUsingEncoding:NSUTF8StringEncoding];
    NSDictionary *query = @{
        (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService: kKeychainService,
        (__bridge id)kSecAttrAccount: account,
        (__bridge id)kSecValueData: pwdData
    };
    SecItemAdd((__bridge CFDictionaryRef)query, NULL);
}

- (NSString *)loadPasswordFromKeychainForAccount:(NSString *)account {
    if (account.length == 0) return nil;
    NSDictionary *query = @{
        (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService: kKeychainService,
        (__bridge id)kSecAttrAccount: account,
        (__bridge id)kSecReturnData: @YES,
        (__bridge id)kSecMatchLimit: (__bridge id)kSecMatchLimitOne
    };
    CFTypeRef result = NULL;
    OSStatus status = SecItemCopyMatching((__bridge CFDictionaryRef)query, &result);
    if (status == errSecSuccess && result != NULL) {
        NSData *data = (__bridge_transfer NSData *)result;
        return [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    }
    return nil;
}

- (void)deletePasswordFromKeychainForAccount:(NSString *)account {
    if (account.length == 0) return;
    NSDictionary *query = @{
        (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService: kKeychainService,
        (__bridge id)kSecAttrAccount: account
    };
    SecItemDelete((__bridge CFDictionaryRef)query);
}

#pragma mark - Preferences

- (void)savePreferences {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    NSString *appleId = [self.appleIdField.stringValue stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    BOOL remember = (self.rememberCheck.state == NSControlStateValueOn);

    [defaults setBool:remember forKey:kPrefRemember];
    [defaults setBool:(self.chinaCheck.state == NSControlStateValueOn) forKey:kPrefChina];
    [defaults setBool:(self.allowLocalCheck.state == NSControlStateValueOn) forKey:kPrefAllowLocal];

    NSString *dir = [self.targetDirField.stringValue stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (dir.length > 0) {
        [defaults setObject:dir forKey:kPrefTargetDir];
    }

    if (remember && appleId.length > 0) {
        [defaults setObject:appleId forKey:kPrefAppleId];
        if (self.passwordField.stringValue.length > 0) {
            [self savePasswordToKeychain:self.passwordField.stringValue forAccount:appleId];
        }
    } else if (!remember && appleId.length > 0) {
        [self deletePasswordFromKeychainForAccount:appleId];
    }
    [defaults synchronize];
}

- (void)restorePreferences {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    BOOL hasRememberKey = ([defaults objectForKey:kPrefRemember] != nil);
    BOOL remember = hasRememberKey ? [defaults boolForKey:kPrefRemember] : YES;
    self.rememberCheck.state = remember ? NSControlStateValueOn : NSControlStateValueOff;

    BOOL hasChinaKey = ([defaults objectForKey:kPrefChina] != nil);
    BOOL china = hasChinaKey ? [defaults boolForKey:kPrefChina] : YES;
    self.chinaCheck.state = china ? NSControlStateValueOn : NSControlStateValueOff;

    self.allowLocalCheck.state = [defaults boolForKey:kPrefAllowLocal] ? NSControlStateValueOn : NSControlStateValueOff;

    NSString *savedDir = [defaults stringForKey:kPrefTargetDir];
    if (savedDir.length > 0) {
        self.targetDirField.stringValue = savedDir;
        [self updateDiskSpaceLabelForPath:savedDir];
    }

    NSString *savedAppleId = [defaults stringForKey:kPrefAppleId];
    if (savedAppleId.length > 0) {
        self.appleIdField.stringValue = savedAppleId;
        if (remember) {
            NSString *savedPwd = [self loadPasswordFromKeychainForAccount:savedAppleId];
            if (savedPwd.length > 0) {
                self.passwordField.stringValue = savedPwd;
            }
        }
    }
}

- (NSString *)projectDir {
    NSString *bundlePath = [[NSBundle mainBundle] bundlePath];
    if ([bundlePath hasSuffix:@".app"]) {
        return [bundlePath stringByDeletingLastPathComponent];
    }
    return [[NSFileManager defaultManager] currentDirectoryPath];
}

- (void)setupMainMenu {
    NSMenu *mainMenu = [[NSMenu alloc] init];

    NSMenuItem *appMenuItem = [[NSMenuItem alloc] init];
    [mainMenu addItem:appMenuItem];
    NSMenu *appMenu = [[NSMenu alloc] init];
    [appMenu addItemWithTitle:@"退出 iCloud 照片同步"
                       action:@selector(terminate:)
                keyEquivalent:@"q"];
    [appMenuItem setSubmenu:appMenu];

    NSMenuItem *editMenuItem = [[NSMenuItem alloc] init];
    [mainMenu addItem:editMenuItem];
    NSMenu *editMenu = [[NSMenu alloc] initWithTitle:@"编辑"];
    [editMenu addItemWithTitle:@"剪切" action:@selector(cut:) keyEquivalent:@"x"];
    [editMenu addItemWithTitle:@"拷贝" action:@selector(copy:) keyEquivalent:@"c"];
    [editMenu addItemWithTitle:@"粘贴" action:@selector(paste:) keyEquivalent:@"v"];
    [editMenu addItemWithTitle:@"全选" action:@selector(selectAll:) keyEquivalent:@"a"];
    [editMenuItem setSubmenu:editMenu];

    [NSApp setMainMenu:mainMenu];
}

- (NSTextField *)makeLabel:(NSString *)text frame:(NSRect)frame bold:(BOOL)bold {
    NSTextField *label = [[NSTextField alloc] initWithFrame:frame];
    label.stringValue = text;
    label.bezeled = NO;
    label.drawsBackground = NO;
    label.editable = NO;
    label.selectable = NO;
    label.font = bold ? [NSFont boldSystemFontOfSize:13] : [NSFont systemFontOfSize:12];
    return label;
}

- (NSBox *)makeSectionBox:(NSString *)title frame:(NSRect)frame {
    NSBox *box = [[NSBox alloc] initWithFrame:frame];
    box.title = title;
    box.titleFont = [NSFont boldSystemFontOfSize:13];
    box.boxType = NSBoxPrimary;
    return box;
}

- (void)applicationDidFinishLaunching:(NSNotification *)notification {
    self.albums = [NSMutableArray array];
    self.stdoutBuffer = [NSMutableData data];
    self.syncState = @"idle";

    [self setupMainMenu];

    NSRect winFrame = NSMakeRect(0, 0, 860, 760);
    self.window = [[NSWindow alloc] initWithContentRect:winFrame
                                              styleMask:(NSWindowStyleMaskTitled |
                                                         NSWindowStyleMaskClosable |
                                                         NSWindowStyleMaskMiniaturizable)
                                                backing:NSBackingStoreBuffered
                                                  defer:NO];
    self.window.title = @"iCloud 云端照片同步到外接硬盘";
    [self.window center];

    NSView *content = self.window.contentView;

    // ========== 1. iCloud 登录区 ==========
    NSBox *loginBox = [self makeSectionBox:@"1. iCloud 云端账号" frame:NSMakeRect(16, 616, 828, 128)];
    [content addSubview:loginBox];
    NSView *lv = loginBox.contentView;

    [lv addSubview:[self makeLabel:@"Apple ID:" frame:NSMakeRect(12, 70, 68, 20) bold:NO]];
    self.appleIdField = [[NSTextField alloc] initWithFrame:NSMakeRect(82, 68, 230, 24)];
    self.appleIdField.placeholderString = @"name@icloud.com";
    [lv addSubview:self.appleIdField];

    [lv addSubview:[self makeLabel:@"密码:" frame:NSMakeRect(326, 70, 42, 20) bold:NO]];
    self.passwordField = [[NSSecureTextField alloc] initWithFrame:NSMakeRect(370, 68, 195, 24)];
    self.passwordField.placeholderString = @"Apple ID 密码";
    [lv addSubview:self.passwordField];

    self.chinaCheck = [NSButton checkboxWithTitle:@"中国大陆账号 (icloud.com.cn)" target:nil action:nil];
    self.chinaCheck.frame = NSMakeRect(578, 70, 230, 20);
    self.chinaCheck.state = NSControlStateValueOn;
    [lv addSubview:self.chinaCheck];

    self.rememberCheck = [NSButton checkboxWithTitle:@"保持登录状态（密码安全存入 macOS 钥匙串，下次自动登录）" target:nil action:nil];
    self.rememberCheck.frame = NSMakeRect(12, 42, 430, 20);
    self.rememberCheck.state = NSControlStateValueOn;
    [lv addSubview:self.rememberCheck];

    self.loginButton = [NSButton buttonWithTitle:@"登录并加载云端相册" target:self action:@selector(onLoginClicked:)];
    self.loginButton.frame = NSMakeRect(12, 8, 165, 28);
    self.loginButton.bezelStyle = NSBezelStyleRounded;
    [lv addSubview:self.loginButton];

    self.logoutButton = [NSButton buttonWithTitle:@"退出登录" target:self action:@selector(onLogoutClicked:)];
    self.logoutButton.frame = NSMakeRect(184, 8, 86, 28);
    self.logoutButton.enabled = NO;
    [lv addSubview:self.logoutButton];

    self.loginStatusLabel = [self makeLabel:@"状态：未登录（首次登录将弹出 2FA 验证码输入框）" frame:NSMakeRect(280, 12, 525, 20) bold:NO];
    self.loginStatusLabel.textColor = [NSColor secondaryLabelColor];
    [lv addSubview:self.loginStatusLabel];

    // ========== 2. 左侧：外接硬盘与筛选条件 ==========
    NSBox *targetBox = [self makeSectionBox:@"2. 外接硬盘与筛选条件" frame:NSMakeRect(16, 350, 468, 256)];
    [content addSubview:targetBox];
    NSView *tv = targetBox.contentView;

    [tv addSubview:[self makeLabel:@"保存目录:" frame:NSMakeRect(12, 198, 66, 20) bold:NO]];
    self.targetDirField = [[NSTextField alloc] initWithFrame:NSMakeRect(80, 196, 260, 24)];
    self.targetDirField.placeholderString = @"/Volumes/你的外接硬盘/iCloudPhotos";
    [tv addSubview:self.targetDirField];

    self.chooseDirButton = [NSButton buttonWithTitle:@"选择硬盘..." target:self action:@selector(onChooseDirClicked:)];
    self.chooseDirButton.frame = NSMakeRect(348, 194, 100, 28);
    [tv addSubview:self.chooseDirButton];

    self.diskSpaceLabel = [self makeLabel:@"请选择 /Volumes/ 下的外接硬盘目录" frame:NSMakeRect(80, 172, 365, 18) bold:NO];
    self.diskSpaceLabel.textColor = [NSColor secondaryLabelColor];
    [tv addSubview:self.diskSpaceLabel];

    self.allowLocalCheck = [NSButton checkboxWithTitle:@"允许写入 Mac 本地目录（关闭外接硬盘防误写校验）" target:nil action:nil];
    self.allowLocalCheck.frame = NSMakeRect(12, 142, 420, 20);
    self.allowLocalCheck.state = NSControlStateValueOff;
    [tv addSubview:self.allowLocalCheck];

    [tv addSubview:[self makeLabel:@"媒体类型:" frame:NSMakeRect(12, 106, 68, 20) bold:YES]];
    self.photosCheck = [NSButton checkboxWithTitle:@"照片" target:nil action:nil];
    self.photosCheck.frame = NSMakeRect(84, 106, 70, 20);
    self.photosCheck.state = NSControlStateValueOn;
    [tv addSubview:self.photosCheck];

    self.videosCheck = [NSButton checkboxWithTitle:@"视频" target:nil action:nil];
    self.videosCheck.frame = NSMakeRect(160, 106, 70, 20);
    self.videosCheck.state = NSControlStateValueOn;
    [tv addSubview:self.videosCheck];

    self.liveVideoCheck = [NSButton checkboxWithTitle:@"实况视频 (Live Photo)" target:nil action:nil];
    self.liveVideoCheck.frame = NSMakeRect(236, 106, 180, 20);
    self.liveVideoCheck.state = NSControlStateValueOn;
    [tv addSubview:self.liveVideoCheck];

    self.dateFilterCheck = [NSButton checkboxWithTitle:@"按拍摄日期范围筛选:" target:self action:@selector(onDateFilterToggled:)];
    self.dateFilterCheck.frame = NSMakeRect(12, 68, 180, 20);
    self.dateFilterCheck.state = NSControlStateValueOff;
    [tv addSubview:self.dateFilterCheck];

    [tv addSubview:[self makeLabel:@"从" frame:NSMakeRect(28, 34, 20, 20) bold:NO]];
    self.dateFromPicker = [[NSDatePicker alloc] initWithFrame:NSMakeRect(50, 32, 130, 24)];
    self.dateFromPicker.datePickerStyle = NSDatePickerStyleTextFieldAndStepper;
    self.dateFromPicker.datePickerElements = NSDatePickerElementFlagYearMonthDay;
    self.dateFromPicker.dateValue = [NSDate dateWithTimeIntervalSinceNow:-365 * 24 * 3600];
    self.dateFromPicker.enabled = NO;
    [tv addSubview:self.dateFromPicker];

    [tv addSubview:[self makeLabel:@"到" frame:NSMakeRect(194, 34, 20, 20) bold:NO]];
    self.dateToPicker = [[NSDatePicker alloc] initWithFrame:NSMakeRect(216, 32, 130, 24)];
    self.dateToPicker.datePickerStyle = NSDatePickerStyleTextFieldAndStepper;
    self.dateToPicker.datePickerElements = NSDatePickerElementFlagYearMonthDay;
    self.dateToPicker.dateValue = [NSDate date];
    self.dateToPicker.enabled = NO;
    [tv addSubview:self.dateToPicker];

    // ========== 3. 右侧：云端相册选择 ==========
    NSBox *albumBox = [self makeSectionBox:@"3. 云端相册选择" frame:NSMakeRect(496, 350, 348, 256)];
    [content addSubview:albumBox];
    NSView *av = albumBox.contentView;

    self.syncAllCheck = [NSButton checkboxWithTitle:@"同步全部云端照片（推荐）" target:self action:@selector(onSyncAllToggled:)];
    self.syncAllCheck.frame = NSMakeRect(12, 200, 220, 20);
    self.syncAllCheck.state = NSControlStateValueOn;
    [av addSubview:self.syncAllCheck];

    self.selectAllAlbumsButton = [NSButton buttonWithTitle:@"全选" target:self action:@selector(onSelectAllAlbums:)];
    self.selectAllAlbumsButton.frame = NSMakeRect(222, 196, 52, 26);
    self.selectAllAlbumsButton.enabled = NO;
    [av addSubview:self.selectAllAlbumsButton];

    self.clearAlbumsButton = [NSButton buttonWithTitle:@"清空" target:self action:@selector(onClearAlbums:)];
    self.clearAlbumsButton.frame = NSMakeRect(278, 196, 52, 26);
    self.clearAlbumsButton.enabled = NO;
    [av addSubview:self.clearAlbumsButton];

    NSScrollView *albumScroll = [[NSScrollView alloc] initWithFrame:NSMakeRect(12, 12, 320, 178)];
    albumScroll.hasVerticalScroller = YES;
    albumScroll.borderType = NSBezelBorder;

    self.albumTableView = [[NSTableView alloc] initWithFrame:albumScroll.bounds];
    NSTableColumn *col = [[NSTableColumn alloc] initWithIdentifier:@"album"];
    col.title = @"登录后自动加载相册（取消上方勾选后可多选）";
    col.width = 300;
    [self.albumTableView addTableColumn:col];
    self.albumTableView.dataSource = self;
    self.albumTableView.delegate = self;
    self.albumTableView.rowHeight = 24;
    self.albumTableView.enabled = NO;
    albumScroll.documentView = self.albumTableView;
    [av addSubview:albumScroll];

    // ========== 4. 底部：同步控制、断点续传进度与实时日志 ==========
    NSBox *ctrlBox = [self makeSectionBox:@"4. 同步控制与断点续传进度" frame:NSMakeRect(16, 16, 828, 324)];
    [content addSubview:ctrlBox];
    NSView *cv = ctrlBox.contentView;

    self.startButton = [NSButton buttonWithTitle:@"开始同步" target:self action:@selector(onStartClicked:)];
    self.startButton.frame = NSMakeRect(12, 266, 110, 30);
    self.startButton.bezelStyle = NSBezelStyleRounded;
    self.startButton.keyEquivalent = @"\r";
    self.startButton.enabled = NO;
    [cv addSubview:self.startButton];

    self.pauseButton = [NSButton buttonWithTitle:@"暂停" target:self action:@selector(onPauseResumeClicked:)];
    self.pauseButton.frame = NSMakeRect(130, 266, 90, 30);
    self.pauseButton.enabled = NO;
    [cv addSubview:self.pauseButton];

    self.stopButton = [NSButton buttonWithTitle:@"停止" target:self action:@selector(onStopClicked:)];
    self.stopButton.frame = NSMakeRect(228, 266, 80, 30);
    self.stopButton.enabled = NO;
    [cv addSubview:self.stopButton];

    self.openFolderButton = [NSButton buttonWithTitle:@"在访达中打开目录" target:self action:@selector(onOpenFolderClicked:)];
    self.openFolderButton.frame = NSMakeRect(660, 266, 152, 30);
    [cv addSubview:self.openFolderButton];

    self.currentFileLabel = [self makeLabel:@"当前文件：等待开始" frame:NSMakeRect(14, 240, 796, 18) bold:NO];
    [cv addSubview:self.currentFileLabel];

    self.fileProgress = [[NSProgressIndicator alloc] initWithFrame:NSMakeRect(14, 216, 796, 18)];
    self.fileProgress.indeterminate = NO;
    self.fileProgress.minValue = 0;
    self.fileProgress.maxValue = 100;
    self.fileProgress.doubleValue = 0;
    [cv addSubview:self.fileProgress];

    self.statsLabel = [self makeLabel:@"统计：新增 0 个 | 跳过 0 个 | 失败 0 个 | 总下载 0.00 B" frame:NSMakeRect(14, 190, 796, 18) bold:YES];
    [cv addSubview:self.statsLabel];

    NSScrollView *logScroll = [[NSScrollView alloc] initWithFrame:NSMakeRect(14, 12, 796, 170)];
    logScroll.hasVerticalScroller = YES;
    logScroll.borderType = NSBezelBorder;

    self.logTextView = [[NSTextView alloc] initWithFrame:NSMakeRect(0, 0, 796, 170)];
    self.logTextView.editable = NO;
    self.logTextView.font = [NSFont monospacedSystemFontOfSize:11.5 weight:NSFontWeightRegular];
    self.logTextView.autoresizingMask = NSViewWidthSizable;
    logScroll.documentView = self.logTextView;
    [cv addSubview:logScroll];

    [self restorePreferences];

    [self.window makeKeyAndOrderFront:nil];
    [NSApp activateIgnoringOtherApps:YES];

    [self startWorkerProcess];
}

#pragma mark - Worker Process

- (void)startWorkerProcess {
    NSString *projDir = [self projectDir];
    NSString *venvPython = [projDir stringByAppendingPathComponent:@".venv/bin/python"];
    NSString *pythonPath = [[NSFileManager defaultManager] isExecutableFileAtPath:venvPython]
        ? venvPython
        : @"/usr/bin/python3";
    NSString *workerScript = [projDir stringByAppendingPathComponent:@"icloud_sync_worker.py"];

    if (![[NSFileManager defaultManager] fileExistsAtPath:workerScript]) {
        [self appendLog:[NSString stringWithFormat:@"错误：找不到后端脚本 %@", workerScript]];
        return;
    }

    self.workerTask = [[NSTask alloc] init];
    self.workerTask.executableURL = [NSURL fileURLWithPath:pythonPath];
    self.workerTask.arguments = @[@"-u", workerScript];
    self.workerTask.currentDirectoryURL = [NSURL fileURLWithPath:projDir];

    self.stdinPipe = [NSPipe pipe];
    self.stdoutPipe = [NSPipe pipe];
    self.workerTask.standardInput = self.stdinPipe;
    self.workerTask.standardOutput = self.stdoutPipe;
    self.workerTask.standardError = self.stdoutPipe;

    __weak typeof(self) weakSelf = self;
    self.stdoutPipe.fileHandleForReading.readabilityHandler = ^(NSFileHandle *handle) {
        NSData *data = [handle availableData];
        if (data.length == 0) {
            handle.readabilityHandler = nil;
            return;
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakSelf processStdoutData:data];
        });
    };

    NSError *err = nil;
    if (![self.workerTask launchAndReturnError:&err]) {
        [self appendLog:[NSString stringWithFormat:@"启动后端进程失败：%@", err.localizedDescription]];
    } else {
        [self appendLog:[NSString stringWithFormat:@"后端同步引擎已启动 (%@)", pythonPath]];
    }
}

- (void)sendCommand:(NSDictionary *)cmd {
    NSError *err = nil;
    NSData *json = [NSJSONSerialization dataWithJSONObject:cmd options:0 error:&err];
    if (!json) return;
    NSMutableData *line = [json mutableCopy];
    [line appendBytes:"\n" length:1];
    @try {
        [self.stdinPipe.fileHandleForWriting writeData:line];
    } @catch (NSException *ex) {
        [self appendLog:[NSString stringWithFormat:@"发送指令失败：%@", ex.reason]];
    }
}

- (void)processStdoutData:(NSData *)data {
    [self.stdoutBuffer appendData:data];

    while (YES) {
        NSData *newline = [NSData dataWithBytes:"\n" length:1];
        NSRange range = [self.stdoutBuffer rangeOfData:newline options:0 range:NSMakeRange(0, self.stdoutBuffer.length)];
        if (range.location == NSNotFound) break;

        NSData *lineData = [self.stdoutBuffer subdataWithRange:NSMakeRange(0, range.location)];
        [self.stdoutBuffer replaceBytesInRange:NSMakeRange(0, range.location + 1) withBytes:NULL length:0];

        if (lineData.length == 0) continue;

        NSError *jsonErr = nil;
        id obj = [NSJSONSerialization JSONObjectWithData:lineData options:0 error:&jsonErr];
        if ([obj isKindOfClass:[NSDictionary class]]) {
            [self handleWorkerEvent:(NSDictionary *)obj];
        } else {
            NSString *raw = [[NSString alloc] initWithData:lineData encoding:NSUTF8StringEncoding];
            if (raw.length > 0) {
                [self appendLog:raw];
            }
        }
    }
}

- (NSString *)formatBytes:(long long)bytes {
    double val = (double)bytes;
    NSArray *units = @[@"B", @"KB", @"MB", @"GB", @"TB"];
    NSUInteger idx = 0;
    while (val >= 1024.0 && idx < units.count - 1) {
        val /= 1024.0;
        idx++;
    }
    return [NSString stringWithFormat:@"%.2f %@", val, units[idx]];
}

- (void)handleWorkerEvent:(NSDictionary *)event {
    NSString *type = event[@"type"];

    if ([type isEqualToString:@"ready"]) {
        if (!self.autoLoginAttempted &&
            self.rememberCheck.state == NSControlStateValueOn &&
            self.appleIdField.stringValue.length > 0 &&
            self.passwordField.stringValue.length > 0) {
            self.autoLoginAttempted = YES;
            [self appendLog:@"检测到已保存的登录凭据，正在自动恢复 iCloud 会话..."];
            [self onLoginClicked:nil];
        }
    } else if ([type isEqualToString:@"log"]) {
        [self appendLog:event[@"message"] ?: @""];
    } else if ([type isEqualToString:@"need_2fa"]) {
        self.loginStatusLabel.stringValue = @"状态：等待输入双重认证 (2FA) 验证码...";
        [self promptFor2FACode:event[@"message"] mode:(event[@"mode"] ?: @"2fa")];
    } else if ([type isEqualToString:@"logged_in"]) {
        self.loggedIn = YES;
        self.loginButton.enabled = YES;
        self.logoutButton.enabled = YES;
        self.loginStatusLabel.stringValue = @"状态：已登录 iCloud 云端";
        self.loginStatusLabel.textColor = [NSColor systemGreenColor];

        [self savePreferences];

        [self.albums removeAllObjects];
        NSArray *rawAlbums = event[@"albums"];
        for (NSDictionary *dict in rawAlbums) {
            AlbumItem *item = [[AlbumItem alloc] init];
            item.name = dict[@"name"] ?: @"";
            item.selected = NO;
            [self.albums addObject:item];
        }
        [self.albumTableView reloadData];
        [self refreshControls];
    } else if ([type isEqualToString:@"logged_out"]) {
        self.loggedIn = NO;
        self.loginButton.enabled = YES;
        self.logoutButton.enabled = NO;
        self.loginStatusLabel.stringValue = @"状态：已退出登录";
        self.loginStatusLabel.textColor = [NSColor secondaryLabelColor];
        [self.albums removeAllObjects];
        [self.albumTableView reloadData];
        [self refreshControls];
    } else if ([type isEqualToString:@"login_error"]) {
        self.loginButton.enabled = YES;
        self.loginStatusLabel.stringValue = [NSString stringWithFormat:@"状态：%@", event[@"message"]];
        self.loginStatusLabel.textColor = [NSColor systemRedColor];
        [self appendLog:[NSString stringWithFormat:@"登录错误：%@", event[@"message"]]];
        [self showAlert:@"登录失败" message:event[@"message"]];
    } else if ([type isEqualToString:@"sync_state"]) {
        self.syncState = event[@"state"] ?: @"idle";
        [self refreshControls];
    } else if ([type isEqualToString:@"sync_error"]) {
        [self showAlert:@"同步提示" message:event[@"message"]];
    } else if ([type isEqualToString:@"progress"]) {
        NSString *fname = event[@"file_name"] ?: @"";
        long long done = [event[@"file_done"] longLongValue];
        long long total = [event[@"file_total"] longLongValue];
        long long speed = [event[@"speed_bps"] longLongValue];
        long long dlCount = [event[@"downloaded_count"] longLongValue];
        long long skipCount = [event[@"skipped_count"] longLongValue];
        long long failCount = [event[@"failed_count"] longLongValue];
        long long totalBytes = [event[@"total_bytes"] longLongValue];

        double pct = total > 0 ? MIN(100.0, (double)done * 100.0 / (double)total) : 0.0;
        self.fileProgress.doubleValue = pct;
        self.currentFileLabel.stringValue = [NSString stringWithFormat:@"当前文件：%@  (%@ / %@ · %@/s)",
                                             fname, [self formatBytes:done], [self formatBytes:total], [self formatBytes:speed]];
        self.statsLabel.stringValue = [NSString stringWithFormat:@"统计：新增 %lld 个 | 跳过 %lld 个 | 失败 %lld 个 | 总下载 %@",
                                       dlCount, skipCount, failCount, [self formatBytes:totalBytes]];
    }
}

#pragma mark - UI Actions

- (void)onLoginClicked:(id)sender {
    NSString *appleId = [self.appleIdField.stringValue stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    NSString *password = self.passwordField.stringValue;
    if (appleId.length == 0 || password.length == 0) {
        [self showAlert:@"提示" message:@"请先填写 Apple ID 和密码。"];
        return;
    }
    self.loginButton.enabled = NO;
    self.loginStatusLabel.textColor = [NSColor secondaryLabelColor];
    self.loginStatusLabel.stringValue = @"状态：正在连接 iCloud 云端...";
    [self sendCommand:@{
        @"action": @"login",
        @"username": appleId,
        @"password": password,
        @"china": @(self.chinaCheck.state == NSControlStateValueOn)
    }];
}

- (void)onLogoutClicked:(id)sender {
    NSString *appleId = [self.appleIdField.stringValue stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (appleId.length > 0) {
        [self deletePasswordFromKeychainForAccount:appleId];
    }
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    [defaults removeObjectForKey:kPrefAppleId];
    [defaults synchronize];

    self.passwordField.stringValue = @"";
    [self sendCommand:@{@"action": @"logout"}];
}

- (void)promptFor2FACode:(NSString *)message mode:(NSString *)mode {
    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = @"iCloud 双重认证 (2FA)";
    alert.informativeText = message ?: @"请输入 6 位验证码：";
    [alert addButtonWithTitle:@"确认验证"];
    [alert addButtonWithTitle:@"取消"];

    NSTextField *input = [[NSTextField alloc] initWithFrame:NSMakeRect(0, 0, 220, 24)];
    input.placeholderString = @"6 位数字验证码";
    alert.accessoryView = input;

    [alert beginSheetModalForWindow:self.window completionHandler:^(NSModalResponse response) {
        if (response == NSAlertFirstButtonReturn) {
            NSString *code = [input.stringValue stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            [self sendCommand:@{
                @"action": @"submit_2fa",
                @"code": code,
                @"mode": mode
            }];
        } else {
            self.loginButton.enabled = YES;
            self.loginStatusLabel.stringValue = @"状态：已取消 2FA 验证";
        }
    }];
}

- (void)onChooseDirClicked:(id)sender {
    NSOpenPanel *panel = [NSOpenPanel openPanel];
    panel.canChooseFiles = NO;
    panel.canChooseDirectories = YES;
    panel.canCreateDirectories = YES;
    panel.allowsMultipleSelection = NO;
    panel.prompt = @"选择此目录";
    panel.directoryURL = [NSURL fileURLWithPath:@"/Volumes"];

    [panel beginSheetModalForWindow:self.window completionHandler:^(NSModalResponse result) {
        if (result == NSModalResponseOK && panel.URL) {
            self.targetDirField.stringValue = panel.URL.path;
            [self updateDiskSpaceLabelForPath:panel.URL.path];
            [self savePreferences];
        }
    }];
}

- (void)updateDiskSpaceLabelForPath:(NSString *)path {
    NSDictionary *attrs = [[NSFileManager defaultManager] attributesOfFileSystemForPath:path error:nil];
    if (attrs) {
        long long freeSize = [attrs[NSFileSystemFreeSize] longLongValue];
        long long totalSize = [attrs[NSFileSystemSize] longLongValue];
        self.diskSpaceLabel.stringValue = [NSString stringWithFormat:@"磁盘空间：可用 %@ / 共 %@",
                                           [self formatBytes:freeSize], [self formatBytes:totalSize]];
    }
}

- (void)onDateFilterToggled:(id)sender {
    BOOL enabled = (self.dateFilterCheck.state == NSControlStateValueOn);
    self.dateFromPicker.enabled = enabled;
    self.dateToPicker.enabled = enabled;
}

- (void)onSyncAllToggled:(id)sender {
    BOOL customAlbums = (self.syncAllCheck.state == NSControlStateValueOff);
    self.albumTableView.enabled = customAlbums;
    self.selectAllAlbumsButton.enabled = customAlbums;
    self.clearAlbumsButton.enabled = customAlbums;
}

- (void)onSelectAllAlbums:(id)sender {
    for (AlbumItem *item in self.albums) item.selected = YES;
    [self.albumTableView reloadData];
}

- (void)onClearAlbums:(id)sender {
    for (AlbumItem *item in self.albums) item.selected = NO;
    [self.albumTableView reloadData];
}

- (void)onStartClicked:(id)sender {
    NSString *targetDir = [self.targetDirField.stringValue stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (targetDir.length == 0) {
        [self showAlert:@"提示" message:@"请先选择外接硬盘保存目录。"];
        return;
    }

    [self savePreferences];

    NSMutableArray<NSString *> *chosenAlbums = [NSMutableArray array];
    BOOL syncAll = (self.syncAllCheck.state == NSControlStateValueOn);
    if (!syncAll) {
        for (AlbumItem *item in self.albums) {
            if (item.selected) [chosenAlbums addObject:item.name];
        }
        if (chosenAlbums.count == 0) {
            [self showAlert:@"提示" message:@"你取消了「同步全部云端照片」，请至少勾选一个相册。"];
            return;
        }
    }

    NSMutableDictionary *cmd = [@{
        @"action": @"start_sync",
        @"target_dir": targetDir,
        @"allow_local": @(self.allowLocalCheck.state == NSControlStateValueOn),
        @"sync_all": @(syncAll),
        @"albums": chosenAlbums,
        @"include_photos": @(self.photosCheck.state == NSControlStateValueOn),
        @"include_videos": @(self.videosCheck.state == NSControlStateValueOn),
        @"include_live_video": @(self.liveVideoCheck.state == NSControlStateValueOn),
    } mutableCopy];

    if (self.dateFilterCheck.state == NSControlStateValueOn) {
        NSDateFormatter *fmt = [[NSDateFormatter alloc] init];
        fmt.dateFormat = @"yyyy-MM-dd";
        cmd[@"date_from"] = [fmt stringFromDate:self.dateFromPicker.dateValue];
        cmd[@"date_to"] = [fmt stringFromDate:self.dateToPicker.dateValue];
    }

    [self sendCommand:cmd];
}

- (void)onPauseResumeClicked:(id)sender {
    if ([self.syncState isEqualToString:@"running"]) {
        [self sendCommand:@{@"action": @"pause"}];
    } else if ([self.syncState isEqualToString:@"paused"]) {
        [self sendCommand:@{@"action": @"resume"}];
    }
}

- (void)onStopClicked:(id)sender {
    [self sendCommand:@{@"action": @"stop"}];
}

- (void)onOpenFolderClicked:(id)sender {
    NSString *path = [self.targetDirField.stringValue stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (path.length == 0) path = @"/Volumes";
    [[NSWorkspace sharedWorkspace] openURL:[NSURL fileURLWithPath:path]];
}

- (void)refreshControls {
    BOOL idle = [self.syncState isEqualToString:@"idle"];
    BOOL running = [self.syncState isEqualToString:@"running"];
    BOOL paused = [self.syncState isEqualToString:@"paused"];

    self.startButton.enabled = self.loggedIn && idle;
    self.pauseButton.enabled = (running || paused);
    self.pauseButton.title = paused ? @"继续" : @"暂停";
    self.stopButton.enabled = (running || paused);
}

#pragma mark - NSTableViewDataSource / Delegate

- (NSInteger)numberOfRowsInTableView:(NSTableView *)tableView {
    return (NSInteger)self.albums.count;
}

- (NSView *)tableView:(NSTableView *)tableView viewForTableColumn:(NSTableColumn *)tableColumn row:(NSInteger)row {
    AlbumItem *item = self.albums[(NSUInteger)row];
    NSButton *check = [tableView makeViewWithIdentifier:@"AlbumCheck" owner:self];
    if (!check) {
        check = [NSButton checkboxWithTitle:@"" target:self action:@selector(onAlbumRowToggled:)];
        check.identifier = @"AlbumCheck";
    }
    check.title = item.name;
    check.tag = row;
    check.state = item.selected ? NSControlStateValueOn : NSControlStateValueOff;
    return check;
}

- (void)onAlbumRowToggled:(NSButton *)sender {
    NSInteger row = sender.tag;
    if (row >= 0 && row < (NSInteger)self.albums.count) {
        self.albums[(NSUInteger)row].selected = (sender.state == NSControlStateValueOn);
    }
}

#pragma mark - Helpers

- (void)appendLog:(NSString *)text {
    NSString *line = [text stringByAppendingString:@"\n"];
    NSDictionary *attrs = @{
        NSFontAttributeName: [NSFont monospacedSystemFontOfSize:11.5 weight:NSFontWeightRegular],
        NSForegroundColorAttributeName: [NSColor labelColor]
    };
    NSAttributedString *attrStr = [[NSAttributedString alloc] initWithString:line attributes:attrs];
    [self.logTextView.textStorage appendAttributedString:attrStr];
    [self.logTextView scrollRangeToVisible:NSMakeRange(self.logTextView.string.length, 0)];
}

- (void)showAlert:(NSString *)title message:(NSString *)message {
    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = title;
    alert.informativeText = message ?: @"";
    [alert beginSheetModalForWindow:self.window completionHandler:nil];
}

- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)sender {
    return YES;
}

- (void)applicationWillTerminate:(NSNotification *)notification {
    [self savePreferences];
    [self sendCommand:@{@"action": @"quit"}];
    if (self.workerTask.isRunning) {
        [self.workerTask terminate];
    }
}

@end

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        NSApplication *app = [NSApplication sharedApplication];
        [app setActivationPolicy:NSApplicationActivationPolicyRegular];
        AppDelegate *delegate = [[AppDelegate alloc] init];
        app.delegate = delegate;
        [app run];
    }
    return 0;
}
