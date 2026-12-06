#if !__has_feature(objc_arc)
#error "LeadMac requires ARC (-fobjc-arc)"
#endif

#import "LeadMacUI.h"
#import "LeadMacGhostLogic.h"
#import "LeadMacHooks.h"
#import <AppKit/AppKit.h>

typedef struct {
    __unsafe_unretained NSString *key;
    __unsafe_unretained NSString *title;
    __unsafe_unretained NSString *subtitle;
} LeadToggleDescriptor;

static const LeadToggleDescriptor kPresenceToggles[] = {
    { @"disableOnlineStatus",       @"Скрывать статус «в сети»",
      @"Заменяет онлайн-статус на «не в сети»" },
    { @"disableMessageReadReceipt", @"Скрывать прочтение сообщений",
      @"Личные чаты, группы, каналы, темы и секретные чаты" },
    { @"disableStoriesReadReceipt", @"Скрывать просмотр историй",
      @"Не попадать в список просмотров и не помечать просмотренными" },
    { @"LeadGhostReadOnReply",      @"Читать при ответе",
      @"Отправлять удержанное прочтение, когда вы пишете в чат" },
    { @"LeadGhostKeepVoiceUnread",  @"Не отмечать голосовые и кружки",
      @"Собеседник не увидит, что вы прослушали аудио/видеосообщение" },
};
static const NSUInteger kPresenceToggleCount = sizeof(kPresenceToggles) / sizeof(kPresenceToggles[0]);

static const LeadToggleDescriptor kActivityToggles[] = {
    { @"disableTypingStatus",               @"Печатает",                  nil },
    { @"disableRecordingVoiceStatus",       @"Записывает голосовое",      nil },
    { @"disableUploadingVoiceStatus",       @"Отправляет голосовое",      nil },
    { @"disableRecordingVideoStatus",       @"Записывает видео",          nil },
    { @"disableUploadingVideoStatus",       @"Отправляет видео",          nil },
    { @"disableRecordingRoundVideoStatus",  @"Записывает кружок",         nil },
    { @"disableUploadingRoundVideoStatus",  @"Отправляет кружок",         nil },
    { @"disableUploadingPhotoStatus",       @"Отправляет фото",           nil },
    { @"disableUploadingFileStatus",        @"Отправляет файл",           nil },
    { @"disableChoosingLocationStatus",     @"Выбирает геопозицию",       nil },
    { @"disableChoosingContactStatus",      @"Выбирает контакт",          nil },
    { @"disableChoosingStickerStatus",      @"Выбирает стикер",           nil },
    { @"disableEmojiInteractionStatus",     @"Эмодзи-взаимодействие",     nil },
    { @"disableEmojiAcknowledgementStatus", @"Просмотр эмодзи",           nil },
    { @"disablePlayingGameStatus",          @"Играет в игру",             nil },
    { @"disableSpeakingInGroupCallStatus",  @"Говорит в голосовом чате",  nil },
};
static const NSUInteger kActivityToggleCount = sizeof(kActivityToggles) / sizeof(kActivityToggles[0]);

static const LeadToggleDescriptor kNetworkExtraToggles[] = {
    { @"disableAllAds",               @"Отключить рекламу",
      @"Блокирует спонсорские сообщения и рекламные каналы" },
    { @"LeadForwardDropAuthor",       @"Пересылка без автора",
      @"Автоматически скрывает «Переслано от…» при пересылке" },
    { @"disableScreenshotNotification", @"Запретить уведомления о скриншоте",
      @"Не отправлять уведомление собеседнику при скриншоте" },
};
static const NSUInteger kNetworkExtraToggleCount = sizeof(kNetworkExtraToggles) / sizeof(kNetworkExtraToggles[0]);

static const NSInteger kLeadMenuItemTag = 0x4C454144; // 'LEAD'

@interface LeadMacUIController : NSObject <NSMenuDelegate, NSWindowDelegate>
@property (nonatomic, strong, nullable) NSPanel *settingsPanel;
@property (nonatomic, strong, nullable) NSButton *masterGhostCheckbox;
@property (nonatomic, strong, nullable) NSMutableDictionary<NSString *, NSButton *> *checkboxByKey;
@property (nonatomic, strong, nullable) NSTextField *activityCountLabel;
@property (nonatomic, strong, nullable) NSButton *activityBulkButton;
@property (nonatomic, strong, nullable) NSButton *fakeDeviceCheckbox;
@property (nonatomic, strong, nullable) NSTextField *fakeDeviceField;
@property (nonatomic, strong, nullable) NSTextField *statusLabel;
@property (nonatomic, strong, nullable) NSMenuItem *ghostMenuItem;
@property (nonatomic, strong, nullable) NSMutableDictionary<NSString *, NSMenuItem *> *presenceMenuItems;
@end

static LeadMacUIController *sLeadUIController = nil;

@implementation LeadMacUIController

- (instancetype)init {
    self = [super init];
    if (self) {
        _checkboxByKey = [NSMutableDictionary dictionary];
        _presenceMenuItems = [NSMutableDictionary dictionary];
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(handleAppDidFinishLaunching:)
                                                     name:NSApplicationDidFinishLaunchingNotification
                                                   object:nil];
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(handleSettingsDidChange:)
                                                     name:kLeadSettingsDidChangeNotification
                                                   object:nil];
    }
    return self;
}

- (void)handleAppDidFinishLaunching:(__unused NSNotification *)note {
    [self installMenuIfNeeded];
    // Telegram may rebuild its mainMenu shortly after launch; ensure Lead stays present.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [self installMenuIfNeeded];
    });
}

- (void)handleSettingsDidChange:(__unused NSNotification *)note {
    dispatch_async(dispatch_get_main_queue(), ^{
        [self refreshControls];
    });
}

#pragma mark - Menu Bar Integration

- (void)installMenuIfNeeded {
    NSMenu *mainMenu = NSApp.mainMenu;
    if (!mainMenu) return;

    for (NSMenuItem *existing in mainMenu.itemArray) {
        if (existing.tag == kLeadMenuItemTag || [existing.title isEqualToString:@"Lead"]) {
            return;
        }
    }

    NSMenuItem *topItem = [[NSMenuItem alloc] initWithTitle:@"Lead" action:nil keyEquivalent:@""];
    topItem.tag = kLeadMenuItemTag;

    NSMenu *leadMenu = [[NSMenu alloc] initWithTitle:@"Lead"];
    leadMenu.delegate = self;

    NSMenuItem *ghostItem = [[NSMenuItem alloc] initWithTitle:@"Ghost Mode"
                                                       action:@selector(toggleGhostModeFromMenu:)
                                                keyEquivalent:@"g"];
    ghostItem.keyEquivalentModifierMask = NSEventModifierFlagControl | NSEventModifierFlagOption | NSEventModifierFlagCommand;
    ghostItem.target = self;
    [leadMenu addItem:ghostItem];
    self.ghostMenuItem = ghostItem;

    NSMenuItem *settingsItem = [[NSMenuItem alloc] initWithTitle:@"Настройки Lead…"
                                                          action:@selector(openSettingsPanel:)
                                                   keyEquivalent:@"l"];
    settingsItem.keyEquivalentModifierMask = NSEventModifierFlagControl | NSEventModifierFlagOption | NSEventModifierFlagCommand;
    settingsItem.target = self;
    [leadMenu addItem:settingsItem];

    [leadMenu addItem:[NSMenuItem separatorItem]];

    for (NSUInteger i = 0; i < kPresenceToggleCount; i++) {
        NSString *key = kPresenceToggles[i].key;
        NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:kPresenceToggles[i].title
                                                      action:@selector(togglePresenceFromMenu:)
                                               keyEquivalent:@""];
        item.target = self;
        item.representedObject = key;
        [leadMenu addItem:item];
        self.presenceMenuItems[key] = item;
    }

    [leadMenu addItem:[NSMenuItem separatorItem]];

    NSMenuItem *exportItem = [[NSMenuItem alloc] initWithTitle:@"Экспорт настроек (JSON в буфер)"
                                                        action:@selector(exportSettingsAction:)
                                                 keyEquivalent:@""];
    exportItem.target = self;
    [leadMenu addItem:exportItem];

    NSMenuItem *importItem = [[NSMenuItem alloc] initWithTitle:@"Импорт настроек (JSON из буфера)"
                                                        action:@selector(importSettingsAction:)
                                                 keyEquivalent:@""];
    importItem.target = self;
    [leadMenu addItem:importItem];

    [leadMenu addItem:[NSMenuItem separatorItem]];

    NSMenuItem *markItem = [[NSMenuItem alloc] initWithTitle:@"Отметить баг ([LeadMacDiag:mark])"
                                                      action:@selector(writeBugMarkAction:)
                                               keyEquivalent:@"b"];
    markItem.keyEquivalentModifierMask = NSEventModifierFlagControl | NSEventModifierFlagOption | NSEventModifierFlagCommand;
    markItem.target = self;
    [leadMenu addItem:markItem];

    NSMenuItem *logItem = [[NSMenuItem alloc] initWithTitle:@"Показать лог LeadMac в Finder"
                                                     action:@selector(revealLogAction:)
                                              keyEquivalent:@""];
    logItem.target = self;
    [leadMenu addItem:logItem];

    topItem.submenu = leadMenu;

    NSInteger insertIndex = mainMenu.numberOfItems;
    if (insertIndex > 1) {
        // Place right before Window/Help menu for native macOS feel
        insertIndex = mainMenu.numberOfItems - 1;
    }
    [mainMenu insertItem:topItem atIndex:insertIndex];
    [self syncMenuState];
    LeadMacLog(@"LeadMac", @"Menu bar item 'Lead' installed", NO);
}

- (void)menuWillOpen:(__unused NSMenu *)menu {
    [self syncMenuState];
}

- (void)syncMenuState {
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    BOOL ghostOn = [d boolForKey:kLeadGhostModeEnabledKey];
    NSInteger enabledSub = LeadMacEnabledGhostFeatureCount(d);
    self.ghostMenuItem.state = ghostOn ? NSControlStateValueOn : NSControlStateValueOff;
    self.ghostMenuItem.title = ghostOn
        ? [NSString stringWithFormat:@"Ghost Mode: Вкл (%ld)", (long)enabledSub]
        : @"Ghost Mode: Выкл";

    for (NSUInteger i = 0; i < kPresenceToggleCount; i++) {
        NSString *key = kPresenceToggles[i].key;
        NSMenuItem *item = self.presenceMenuItems[key];
        item.state = [d boolForKey:key] ? NSControlStateValueOn : NSControlStateValueOff;
    }
}

#pragma mark - Menu Actions

- (void)toggleGhostModeFromMenu:(__unused id)sender {
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    if ([d boolForKey:kLeadGhostModeEnabledKey]) {
        [d setBool:NO forKey:kLeadGhostModeEnabledKey];
    } else {
        LeadMacEnableGhostMode(d);
    }
    LeadMacInvalidateConfigCache();
    [[NSNotificationCenter defaultCenter] postNotificationName:kLeadSettingsDidChangeNotification object:nil];
}

- (void)togglePresenceFromMenu:(NSMenuItem *)sender {
    NSString *key = [sender.representedObject isKindOfClass:[NSString class]] ? sender.representedObject : nil;
    if (!key.length) return;
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    [d setBool:![d boolForKey:key] forKey:key];
    LeadMacInvalidateConfigCache();
    [[NSNotificationCenter defaultCenter] postNotificationName:kLeadSettingsDidChangeNotification object:key];
}

- (void)writeBugMarkAction:(__unused id)sender {
    NSInteger n = LeadMacWriteBugMark();
    [self setStatusMessage:[NSString stringWithFormat:@"Записана метка бага #%ld", (long)n]];
}

- (void)revealLogAction:(__unused id)sender {
    NSString *path = LeadMacLogFilePath();
    [[NSWorkspace sharedWorkspace] selectFile:path inFileViewerRootedAtPath:@""];
}

- (void)exportSettingsAction:(__unused id)sender {
    NSString *json = LeadMacExportSettingsJSON(nil);
    if (!json.length) {
        [self setStatusMessage:@"Не удалось сформировать JSON настроек"];
        return;
    }
    NSPasteboard *pb = [NSPasteboard generalPasteboard];
    [pb clearContents];
    [pb setString:json forType:NSPasteboardTypeString];
    [self setStatusMessage:@"Настройки Lead скопированы в буфер (JSON)"];
}

- (void)importSettingsAction:(__unused id)sender {
    NSString *raw = [[NSPasteboard generalPasteboard] stringForType:NSPasteboardTypeString];
    NSInteger count = LeadMacImportSettingsJSON(raw, nil);
    if (count <= 0) {
        [self setStatusMessage:@"В буфере нет корректного JSON настроек Lead"];
        return;
    }
    LeadMacInvalidateConfigCache();
    [[NSNotificationCenter defaultCenter] postNotificationName:kLeadSettingsDidChangeNotification object:nil];
    [self setStatusMessage:[NSString stringWithFormat:@"Импортировано настроек: %ld", (long)count]];
}

- (void)setStatusMessage:(NSString *)msg {
    if (self.statusLabel) {
        self.statusLabel.stringValue = msg ?: @"";
    }
}

#pragma mark - Settings Panel (Lazy-Loaded Native AppKit)

- (void)openSettingsPanel:(__unused id)sender {
    if (!self.settingsPanel) {
        [self buildSettingsPanel];
    }
    [self refreshControls];
    [self.settingsPanel center];
    [self.settingsPanel makeKeyAndOrderFront:nil];
    if (@available(macOS 14.0, *)) {
        [NSApp activate];
    } else {
        [NSApp activateIgnoringOtherApps:YES];
    }
}

- (NSTextField *)makeLabel:(NSString *)text font:(NSFont *)font color:(NSColor *)color frame:(NSRect)frame {
    NSTextField *label = [[NSTextField alloc] initWithFrame:frame];
    label.stringValue = text;
    label.font = font;
    label.textColor = color;
    label.bezeled = NO;
    label.drawsBackground = NO;
    label.editable = NO;
    label.selectable = NO;
    label.usesSingleLineMode = NO;
    label.lineBreakMode = NSLineBreakByWordWrapping;
    return label;
}

- (NSButton *)makeCheckbox:(NSString *)title key:(NSString *)key frame:(NSRect)frame action:(SEL)action {
    NSButton *btn = [[NSButton alloc] initWithFrame:frame];
    [btn setButtonType:NSButtonTypeSwitch];
    btn.title = title;
    btn.font = [NSFont systemFontOfSize:13.0];
    btn.target = self;
    btn.action = action;
    btn.identifier = key;
    return btn;
}

- (void)buildSettingsPanel {
    NSRect rect = NSMakeRect(0, 0, 560, 500);
    NSPanel *panel = [[NSPanel alloc] initWithContentRect:rect
                                                styleMask:(NSWindowStyleMaskTitled |
                                                           NSWindowStyleMaskClosable)
                                                  backing:NSBackingStoreBuffered
                                                    defer:YES];
    panel.title = @"Настройки Lead for macOS";
    panel.releasedWhenClosed = NO;
    panel.delegate = self;
    self.settingsPanel = panel;

    NSView *root = panel.contentView;

    NSTabView *tabs = [[NSTabView alloc] initWithFrame:NSMakeRect(16, 44, 528, 442)];
    [root addSubview:tabs];

    NSRect contentRect = tabs.contentRect;
    CGFloat cw = contentRect.size.width > 400 ? contentRect.size.width : 504.0;
    CGFloat ch = contentRect.size.height > 320 ? contentRect.size.height : 390.0;

    // ---- Tab 1: Presence (Ghost Mode) ----
    NSTabViewItem *presenceTab = [[NSTabViewItem alloc] initWithIdentifier:@"presence"];
    presenceTab.label = @"Ghost Mode";
    NSView *pView = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, cw, ch)];
    presenceTab.view = pView;

    NSButton *master = [self makeCheckbox:@"Включить Ghost Mode (главный переключатель)"
                                      key:kLeadGhostModeEnabledKey
                                    frame:NSMakeRect(16, ch - 36, cw - 32, 24)
                                   action:@selector(masterGhostCheckboxChanged:)];
    master.font = [NSFont boldSystemFontOfSize:13.5];
    [pView addSubview:master];
    self.masterGhostCheckbox = master;

    NSBox *sep = [[NSBox alloc] initWithFrame:NSMakeRect(16, ch - 46, cw - 32, 1)];
    sep.boxType = NSBoxSeparator;
    [pView addSubview:sep];

    CGFloat y = ch - 78;
    for (NSUInteger i = 0; i < kPresenceToggleCount; i++) {
        NSString *key = kPresenceToggles[i].key;
        NSButton *cb = [self makeCheckbox:kPresenceToggles[i].title
                                      key:key
                                    frame:NSMakeRect(16, y, cw - 32, 20)
                                   action:@selector(featureCheckboxChanged:)];
        [pView addSubview:cb];
        self.checkboxByKey[key] = cb;

        if (kPresenceToggles[i].subtitle) {
            NSTextField *sub = [self makeLabel:kPresenceToggles[i].subtitle
                                          font:[NSFont systemFontOfSize:11.0]
                                         color:[NSColor secondaryLabelColor]
                                         frame:NSMakeRect(36, y - 16, cw - 52, 16)];
            [pView addSubview:sub];
        }
        y -= 48;
    }

    NSTextField *hint = [self makeLabel:@"Совет: для работы перехвата в Telegram 13.4.0 в Debug-меню должен быть выбран Network Engine → MtProtoKit."
                                   font:[NSFont systemFontOfSize:11.0]
                                  color:[NSColor secondaryLabelColor]
                                  frame:NSMakeRect(16, 12, cw - 32, 30)];
    [pView addSubview:hint];
    [tabs addTabViewItem:presenceTab];

    // ---- Tab 2: Activity (16 toggles + Bulk Toggle) ----
    NSTabViewItem *activityTab = [[NSTabViewItem alloc] initWithIdentifier:@"activity"];
    activityTab.label = @"Активность (16)";
    NSView *aView = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, cw, ch)];
    activityTab.view = aView;

    NSTextField *countLbl = [self makeLabel:@"Скрыто активностей: 0 из 16"
                                       font:[NSFont boldSystemFontOfSize:12.5]
                                      color:[NSColor labelColor]
                                      frame:NSMakeRect(16, ch - 34, 280, 20)];
    [aView addSubview:countLbl];
    self.activityCountLabel = countLbl;

    NSButton *bulkBtn = [[NSButton alloc] initWithFrame:NSMakeRect(cw - 176, ch - 39, 160, 28)];
    bulkBtn.bezelStyle = NSBezelStyleRounded;
    bulkBtn.title = @"Скрыть все";
    bulkBtn.target = self;
    bulkBtn.action = @selector(toggleAllActivitiesAction:);
    [aView addSubview:bulkBtn];
    self.activityBulkButton = bulkBtn;

    NSBox *aSep = [[NSBox alloc] initWithFrame:NSMakeRect(16, ch - 48, cw - 32, 1)];
    aSep.boxType = NSBoxSeparator;
    [aView addSubview:aSep];

    // 2 columns x 8 rows
    CGFloat colW = (cw - 44.0) / 2.0;
    for (NSUInteger i = 0; i < kActivityToggleCount; i++) {
        NSUInteger col = i / 8;
        NSUInteger row = i % 8;
        CGFloat x = (col == 0) ? 16.0 : (28.0 + colW);
        CGFloat rowY = (ch - 82.0) - (CGFloat)row * 34.0;
        NSString *key = kActivityToggles[i].key;
        NSButton *cb = [self makeCheckbox:kActivityToggles[i].title
                                      key:key
                                    frame:NSMakeRect(x, rowY, colW, 22)
                                   action:@selector(featureCheckboxChanged:)];
        [aView addSubview:cb];
        self.checkboxByKey[key] = cb;
    }

    NSTextField *aHint = [self makeLabel:@"Галочка = скрывать статус от собеседника (работает при включённом Ghost Mode)."
                                    font:[NSFont systemFontOfSize:11.0]
                                   color:[NSColor secondaryLabelColor]
                                   frame:NSMakeRect(16, 10, cw - 32, 36)];
    aHint.usesSingleLineMode = NO;
    aHint.lineBreakMode = NSLineBreakByWordWrapping;
    [aView addSubview:aHint];
    [tabs addTabViewItem:activityTab];

    // ---- Tab 3: Network Extras & Backup ----
    NSTabViewItem *extrasTab = [[NSTabViewItem alloc] initWithIdentifier:@"extras"];
    extrasTab.label = @"Сеть и прочее";
    NSView *eView = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, cw, ch)];
    extrasTab.view = eView;

    CGFloat ey = ch - 42;
    for (NSUInteger i = 0; i < kNetworkExtraToggleCount; i++) {
        NSString *key = kNetworkExtraToggles[i].key;
        NSButton *cb = [self makeCheckbox:kNetworkExtraToggles[i].title
                                      key:key
                                    frame:NSMakeRect(16, ey, cw - 32, 20)
                                   action:@selector(featureCheckboxChanged:)];
        [eView addSubview:cb];
        self.checkboxByKey[key] = cb;

        NSTextField *sub = [self makeLabel:kNetworkExtraToggles[i].subtitle
                                      font:[NSFont systemFontOfSize:11.0]
                                     color:[NSColor secondaryLabelColor]
                                     frame:NSMakeRect(36, ey - 16, cw - 52, 16)];
        [eView addSubview:sub];
        ey -= 48;
    }

    NSBox *eSep1 = [[NSBox alloc] initWithFrame:NSMakeRect(16, ey + 6, cw - 32, 1)];
    eSep1.boxType = NSBoxSeparator;
    [eView addSubview:eSep1];

    NSButton *fakeDevCb = [self makeCheckbox:@"Подменить имя устройства в «Активных сессиях»"
                                         key:kLeadFakeDeviceEnabledKey
                                       frame:NSMakeRect(16, ey - 24, cw - 32, 20)
                                      action:@selector(fakeDeviceChanged:)];
    [eView addSubview:fakeDevCb];
    self.fakeDeviceCheckbox = fakeDevCb;

    NSTextField *devField = [[NSTextField alloc] initWithFrame:NSMakeRect(36, ey - 58, cw - 186, 24)];
    devField.placeholderString = @"Например: MacBook Pro";
    devField.target = self;
    devField.action = @selector(saveDeviceNameAction:);
    [eView addSubview:devField];
    self.fakeDeviceField = devField;

    NSButton *saveDevBtn = [[NSButton alloc] initWithFrame:NSMakeRect(cw - 142, ey - 60, 126, 28)];
    saveDevBtn.bezelStyle = NSBezelStyleRounded;
    saveDevBtn.title = @"Сохранить имя";
    saveDevBtn.target = self;
    saveDevBtn.action = @selector(saveDeviceNameAction:);
    [eView addSubview:saveDevBtn];

    NSTextField *devHint = [self makeLabel:@"Новое имя устройства вступает в силу после перезапуска Telegram."
                                      font:[NSFont systemFontOfSize:11.0]
                                     color:[NSColor secondaryLabelColor]
                                     frame:NSMakeRect(36, ey - 80, cw - 52, 16)];
    [eView addSubview:devHint];

    NSBox *eSep2 = [[NSBox alloc] initWithFrame:NSMakeRect(16, 76, cw - 32, 1)];
    eSep2.boxType = NSBoxSeparator;
    [eView addSubview:eSep2];

    CGFloat halfBtnW = (cw - 48.0) / 2.0;
    NSButton *expBtn = [[NSButton alloc] initWithFrame:NSMakeRect(16, 34, halfBtnW, 28)];
    expBtn.bezelStyle = NSBezelStyleRounded;
    expBtn.title = @"Экспорт JSON в буфер";
    expBtn.target = self;
    expBtn.action = @selector(exportSettingsAction:);
    [eView addSubview:expBtn];

    NSButton *impBtn = [[NSButton alloc] initWithFrame:NSMakeRect(32 + halfBtnW, 34, halfBtnW, 28)];
    impBtn.bezelStyle = NSBezelStyleRounded;
    impBtn.title = @"Импорт JSON из буфера";
    impBtn.target = self;
    impBtn.action = @selector(importSettingsAction:);
    [eView addSubview:impBtn];

    NSTextField *jsonHint = [self makeLabel:@"Формат совместим с Lead на iOS (экспорт/импорт через буфер)."
                                       font:[NSFont systemFontOfSize:11.0]
                                      color:[NSColor secondaryLabelColor]
                                      frame:NSMakeRect(16, 10, cw - 32, 16)];
    [eView addSubview:jsonHint];
    [tabs addTabViewItem:extrasTab];

    // Bottom status bar
    NSTextField *status = [self makeLabel:@""
                                     font:[NSFont systemFontOfSize:11.5]
                                    color:[NSColor secondaryLabelColor]
                                    frame:NSMakeRect(20, 14, 520, 20)];
    [root addSubview:status];
    self.statusLabel = status;
}

#pragma mark - Panel Control Actions

- (void)masterGhostCheckboxChanged:(NSButton *)sender {
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    if (sender.state == NSControlStateValueOn) {
        BOOL picked = LeadMacEnableGhostMode(d);
        if (picked) {
            [self setStatusMessage:@"Включены базовые настройки Ghost Mode (4)"];
        }
    } else {
        [d setBool:NO forKey:kLeadGhostModeEnabledKey];
    }
    LeadMacInvalidateConfigCache();
    [[NSNotificationCenter defaultCenter] postNotificationName:kLeadSettingsDidChangeNotification object:nil];
}

- (void)featureCheckboxChanged:(NSButton *)sender {
    NSString *key = sender.identifier;
    if (!key.length) return;
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    [d setBool:(sender.state == NSControlStateValueOn) forKey:key];
    LeadMacInvalidateConfigCache();
    [[NSNotificationCenter defaultCenter] postNotificationName:kLeadSettingsDidChangeNotification object:key];
}

- (void)toggleAllActivitiesAction:(__unused id)sender {
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    BOOL allOn = YES;
    for (NSString *key in LeadMacActivityKeys()) {
        if (![d boolForKey:key]) {
            allOn = NO;
            break;
        }
    }
    BOOL target = !allOn;
    for (NSString *key in LeadMacActivityKeys()) {
        [d setBool:target forKey:key];
    }
    LeadMacInvalidateConfigCache();
    [[NSNotificationCenter defaultCenter] postNotificationName:kLeadSettingsDidChangeNotification object:nil];
}

- (void)fakeDeviceChanged:(NSButton *)sender {
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    BOOL on = (sender.state == NSControlStateValueOn);
    if (on && self.fakeDeviceField) {
        NSString *trimmed = [self.fakeDeviceField.stringValue stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (trimmed.length > 0) {
            [d setObject:LeadMacTruncateString(trimmed, 64) forKey:kLeadFakeDeviceNameKey];
        }
    }
    [d setBool:on forKey:kLeadFakeDeviceEnabledKey];
    LeadMacInvalidateConfigCache();
    [[NSNotificationCenter defaultCenter] postNotificationName:kLeadSettingsDidChangeNotification object:kLeadFakeDeviceEnabledKey];
}

- (void)saveDeviceNameAction:(__unused id)sender {
    NSString *raw = self.fakeDeviceField.stringValue ?: @"";
    NSString *trimmed = [raw stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    trimmed = LeadMacTruncateString(trimmed, 64);
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    if (trimmed.length > 0) {
        [d setObject:trimmed forKey:kLeadFakeDeviceNameKey];
        [self setStatusMessage:[NSString stringWithFormat:@"Имя устройства сохранено: %@", trimmed]];
    } else {
        [d removeObjectForKey:kLeadFakeDeviceNameKey];
        [d setBool:NO forKey:kLeadFakeDeviceEnabledKey];
        [self setStatusMessage:@"Имя устройства сброшено"];
    }
    LeadMacInvalidateConfigCache();
    [[NSNotificationCenter defaultCenter] postNotificationName:kLeadSettingsDidChangeNotification object:kLeadFakeDeviceNameKey];
}

- (void)refreshControls {
    [self syncMenuState];
    if (!self.settingsPanel) return;

    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    BOOL ghostOn = [d boolForKey:kLeadGhostModeEnabledKey];
    self.masterGhostCheckbox.state = ghostOn ? NSControlStateValueOn : NSControlStateValueOff;

    for (NSString *key in self.checkboxByKey) {
        NSButton *cb = self.checkboxByKey[key];
        cb.state = [d boolForKey:key] ? NSControlStateValueOn : NSControlStateValueOff;
    }

    NSInteger activeActivities = 0;
    for (NSString *key in LeadMacActivityKeys()) {
        if ([d boolForKey:key]) activeActivities++;
    }
    self.activityCountLabel.stringValue = [NSString stringWithFormat:@"Скрыто активностей: %ld из %lu",
                                           (long)activeActivities, (unsigned long)kActivityToggleCount];
    self.activityBulkButton.title = (activeActivities == (NSInteger)kActivityToggleCount)
        ? @"Не скрывать все"
        : @"Скрыть все";

    self.fakeDeviceCheckbox.state = [d boolForKey:kLeadFakeDeviceEnabledKey] ? NSControlStateValueOn : NSControlStateValueOff;

    BOOL fieldIsEditing = (self.settingsPanel.firstResponder != nil &&
                           [self.settingsPanel.firstResponder isKindOfClass:[NSTextView class]] &&
                           [(NSTextView *)self.settingsPanel.firstResponder delegate] == (id)self.fakeDeviceField);
    if (!fieldIsEditing) {
        self.fakeDeviceField.stringValue = [d stringForKey:kLeadFakeDeviceNameKey] ?: @"";
    }
}

@end

void LeadMacUIInstall(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        // Register synchronously before NSApp runs so didFinishLaunching is never missed.
        sLeadUIController = [[LeadMacUIController alloc] init];
        dispatch_async(dispatch_get_main_queue(), ^{
            [sLeadUIController installMenuIfNeeded];
        });
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [sLeadUIController installMenuIfNeeded];
        });
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [sLeadUIController installMenuIfNeeded];
        });
    });
}
