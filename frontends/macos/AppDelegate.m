/*
 * ColecoAppDelegate -- the window, the menu bar and the session's lifetime.
 *
 * Copyright (C) 2026 Thomas Cherryhomes
 * SPDX-License-Identifier: GPL-3.0-or-later
 */

#import "AppDelegate.h"

#import "ColecoKeyForward.h"
#import "DisplayView.h"
#import "SettingsWindow.h"
#import "controllers/ControllersWindow.h"
#import "debugger/DebuggerWindow.h"
#import "help/HelpWindow.h"

#include <stdlib.h>
#include <string.h>

/* How long a gamepad connect/disconnect or reset message stays over the
 * picture. */
#define TOAST_SECONDS 3.0

static NSString *nsstr(const char *text)
{
    NSString *res = text ? [NSString stringWithUTF8String:text] : nil;
    return res ? res : @"";
}

@class ColecoAppDelegate;

/* The content view sits between AppKit and the session: it forwards keys to
 * it. Keeping it here rather than in DisplayView leaves the display purely
 * about pixels. */
@interface ColecoContentView : NSView
@property (nonatomic) colecosession *session;
@property (nonatomic, weak) ColecoAppDelegate *owner;
@end

@interface ColecoAppDelegate ()
- (BOOL)handleAppKey:(uint32_t)keysym;
- (void)runSysaction:(int)sysact;
@end

@implementation ColecoContentView

- (BOOL)acceptsFirstResponder { return YES; }

- (void)keyDown:(NSEvent *)evt
{
    if ([evt isARepeat]) return;
    /* Command shortcuts are the menus'. One no menu claims still arrives
     * here, but AppKit sends no keyUp while Command is down, so forwarding it
     * would leave the machine holding the key. */
    if ([evt modifierFlags] & NSEventModifierFlagCommand) return;
    const uint32_t keysym = ColecoKeysymFromEvent(evt);
    if (!keysym) return;
    /* F9, F12 and a key bound to a console action are the app's, on the
     * leading edge only (repeats were dropped above) */
    if ([self.owner handleAppKey:keysym]) return;
    colecosession_key(self.session, keysym, 1);
}

- (void)keyUp:(NSEvent *)evt
{
    const uint32_t keysym = ColecoKeysymFromEvent(evt);
    if (keysym) colecosession_key(self.session, keysym, 0);
}

/* Modifier keys arrive as flagsChanged, not keyDown/keyUp, and both fire
 * buttons are modifiers in the default bindings -- so without this the
 * machine never sees a shot fired from the keyboard. */
- (void)flagsChanged:(NSEvent *)evt
{
    int down = 0;
    const uint32_t keysym = ColecoKeysymFromFlagsChange(evt, &down);
    if (!keysym) return;
    if (down && [self.owner handleAppKey:keysym]) return;
    colecosession_key(self.session, keysym, down);
}
@end

@implementation ColecoAppDelegate {
    colecosession *_session;
    const char *_cartPath;
    NSWindow *_window;
    ColecoDisplayView *_display;
    ColecoContentView *_content;
    NSTextField *_status;
    NSTimer *_statusTimer;
    ColecoSettingsWindow *_settings;
    BOOL _terminating;

    ColecoControllersWindow *_controllers;
    NSTimer *_sysactTimer;
    /* the transient message over the picture */
    NSTextField *_toast;
    unsigned _toastGeneration;
    NSUInteger _toastSerial;
    NSWindow *_logWindow;
    NSTextView *_logView;
    NSTimer *_logTimer;
}

- (instancetype)initWithSession:(colecosession *)session
                       cartPath:(const char *)cartPath
{
    self = [super init];
    if (!self) return nil;
    _session = session;
    _cartPath = cartPath;
    return self;
}

- (void)applicationDidFinishLaunching:(NSNotification *)note
{
    (void)note;

    /* The machine thread's pacing is the music's tempo: opt out of App Nap and
     * timer coalescing for as long as the app runs. */
    static id s_activity;
    s_activity = [[NSProcessInfo processInfo]
        beginActivityWithOptions:(NSActivityUserInitiated |
                                  NSActivityLatencyCritical)
                          reason:@"Emulation and audio pacing"];

    _window = [[NSWindow alloc]
        initWithContentRect:NSMakeRect(0, 0, 848, 636)
                  styleMask:(NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                             NSWindowStyleMaskMiniaturizable |
                             NSWindowStyleMaskResizable)
                    backing:NSBackingStoreBuffered
                      defer:NO];
    [_window setTitle:@"FujiNet Go ColecoVision"];
    /* Full screen is where Game Mode (Info.plist) engages. */
    [_window setCollectionBehavior:NSWindowCollectionBehaviorFullScreenPrimary];
    [_window center];

    _content = [[ColecoContentView alloc]
        initWithFrame:[[_window contentView] bounds]];
    _content.session = _session;
    _content.owner = self;
    [_content setAutoresizingMask:NSViewWidthSizable | NSViewHeightSizable];
    /* layer-backed, so the display's layer and the toast over it composite in
     * the order they were added */
    [_content setWantsLayer:YES];

    _display = [[ColecoDisplayView alloc] initWithSession:_session];
    [_display setFrame:[_content bounds]];
    [_display setAutoresizingMask:NSViewWidthSizable | NSViewHeightSizable];
    [_display setTvAspect:colecosession_get_int(_session, "tv_aspect", 1) != 0];
    [_display setSmooth:colecosession_get_int(_session, "smooth", 0) != 0];
    [_content addSubview:_display];

    /* The toast: a label over the top of the picture that fades. */
    _toast = [NSTextField labelWithString:@""];
    _toast.font = [NSFont boldSystemFontOfSize:13];
    _toast.textColor = NSColor.whiteColor;
    _toast.drawsBackground = YES;
    _toast.backgroundColor = [NSColor colorWithWhite:0.0 alpha:0.7];
    _toast.alignment = NSTextAlignmentCenter;
    _toast.alphaValue = 0.0;
    [_toast setFrame:NSMakeRect(0, [_content bounds].size.height - 34, [_content bounds].size.width, 26)];
    [_toast setAutoresizingMask:NSViewWidthSizable | NSViewMinYMargin];
    [_content addSubview:_toast];

    [_window setContentView:_content];
    [self buildMenu];
    [_window makeKeyAndOrderFront:nil];
    [_window makeFirstResponder:_content];
    [_window setDelegate:self];
    [_window registerForDraggedTypes:@[NSPasteboardTypeFileURL]];

    __weak ColecoAppDelegate *weakDelegate = self;
    _controllers = [[ColecoControllersWindow alloc] initWithSession:_session
                                                           appKeys:^BOOL(uint32_t keysym) {
        return [weakDelegate handleAppKey:keysym];
    }];
    _controllers.sysactionHandler = ^(int sysact) { [weakDelegate runSysaction:sysact]; };

    colecosession_start_opts opts;
    colecosession_default_opts(_session, &opts);
    if (_cartPath) opts.cart_path = _cartPath;
    if (colecosession_start(_session, &opts) != 0) {
        /* Show the window anyway: the usual reason to be here is a fresh
         * install with no BIOS, and the window is where the import lives. */
        [self reportRefusal:@"Could not start"
                      error:[NSString stringWithUTF8String:
                                 colecosession_last_error(_session)]];
    }

    /* No toast for the pads already attached at launch. */
    _toastGeneration = colecosession_gamepad_generation(_session);

    /* The family's launch hooks, for when the app misbehaves before a menu
     * is reachable (the old keypad name still works). */
    if (getenv("COLECO_OPEN_CONTROLLERS") || getenv("COLECO_OPEN_KEYPAD"))
        [_controllers toggle];
    if (getenv("COLECO_OPEN_DEBUGGER"))
        [DebuggerWindow showForSession:_session];

    __weak ColecoAppDelegate *weakSelf = self;
    _statusTimer = [NSTimer scheduledTimerWithTimeInterval:1.0
        repeats:YES block:^(NSTimer *tmr) { (void)tmr; [weakSelf updateTitle]; }];
    /* System actions the gamepad thread resolved (it cannot touch AppKit) and
     * gamepads coming and going: well inside 50 ms. */
    _sysactTimer = [NSTimer scheduledTimerWithTimeInterval:0.05
        repeats:YES block:^(NSTimer *tmr) { (void)tmr; [weakSelf sysactTick]; }];
    _sysactTimer.tolerance = 0.01;
    [self updateTitle];
}

/* What the 50 ms timer does: the console actions a gamepad button posted, and
 * a toast when a gamepad came or went. */
- (void)sysactTick
{
    int sysact;
    while (colecosession_sysaction_take(_session, &sysact)) [self runSysaction:sysact];
    const unsigned gen = colecosession_gamepad_generation(_session);
    if (gen != _toastGeneration) {
        _toastGeneration = gen;
        char msg[160];
        if (colecosession_gamepad_last_event(_session, msg, (int)sizeof msg) > 0)
            [self showToast:nsstr(msg)];
    }
}

- (void)showToast:(NSString *)text
{
    if (!text) return;
    _toast.stringValue = text;
    _toast.alphaValue = 1.0;
    const NSUInteger serial = ++_toastSerial;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(TOAST_SECONDS * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        /* a newer message restarts the clock */
        if (serial != self->_toastSerial) return;
        [NSAnimationContext runAnimationGroup:^(NSAnimationContext *ctx) {
            ctx.duration = 0.5;
            self->_toast.animator.alphaValue = 0.0;
        } completionHandler:nil];
    });
}

/* A console action (COLECO_SYSACT_*) run on the UI thread, from a key, a
 * gamepad button, the strip or a menu item. */
- (void)runSysaction:(int)sysact
{
    switch (sysact) {
    case COLECO_SYSACT_RESET:
        colecosession_sysaction(_session, sysact);
        [self showToast:@"Console reset"];
        break;
    case COLECO_SYSACT_RESET_CONFIG:
        colecosession_sysaction(_session, sysact);
        [self showToast:@"Back to the FujiNet CONFIG client"];
        break;
    default:
        break;
    }
    [self updateTitle];
}

/* F9 and F12 are the app's, not bindable; then a key bound to a console
 * action. YES when taken. */
- (BOOL)handleAppKey:(uint32_t)keysym
{
    if (keysym == COLECOSESSION_KEYSYM_F9) { [_controllers toggle]; return YES; }
    if (keysym == COLECOSESSION_KEYSYM_F12) { [DebuggerWindow toggleForSession:_session]; return YES; }
    const int sysact = colecosession_key_sysaction(_session, keysym);
    if (sysact >= 0) { [self runSysaction:sysact]; return YES; }
    return NO;
}

- (void)updateTitle
{
    const char *state;
    if (!colecosession_is_running(_session))                state = "Stopped";
    else if (!colecosession_cart_mailbox_live(_session))    state = "No FujiNet cartridge";
    else if (colecosession_cart_link_up(_session))          state = "FujiNet connected";
    else                                                    state = "FujiNet: link down";
    /* The title bar is the status bar here: an AppKit window has no natural
     * place for one, and a floating HUD over the picture would be worse. */
    [_window setTitle:[NSString stringWithFormat:@"FujiNet Go ColecoVision — %s",
                       state]];
}

/* Losing key status with keys held would leave the machine believing they are
 * still down. */
- (void)windowDidResignKey:(NSNotification *)note
{
    if (_session && note.object == _window) colecosession_release_all(_session);
}

- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)app
{
    (void)app;
    return YES;
}

- (void)applicationWillTerminate:(NSNotification *)note
{
    (void)note;
    _terminating = YES;
    /* Close the windows while the session is alive: AppKit closes them after
     * this returns, and their resign-key / will-close handlers use it. */
    _window.delegate = nil;
    for (NSWindow *w in [[NSApp windows] copy])
        if (w != _window) [w close];
    [_statusTimer invalidate];
    [_sysactTimer invalidate];
    [_display stop];
    colecosession_stop(_session);
    colecosession_free(_session);
    _session = NULL;
}

/* ---- menu ---------------------------------------------------------------- */

- (void)buildMenu
{
    NSMenu *bar = [[NSMenu alloc] init];

    NSMenuItem *appItem = [[NSMenuItem alloc] init];
    NSMenu *appMenu = [[NSMenu alloc] init];
    [[appMenu addItemWithTitle:@"About FujiNet Go ColecoVision"
                        action:@selector(showAbout:)
                 keyEquivalent:@""] setTarget:self];
    [appMenu addItem:[NSMenuItem separatorItem]];
    /* Command-comma, where every Mac application puts its settings. */
    [[appMenu addItemWithTitle:@"Settings…" action:@selector(showSettings:)
                 keyEquivalent:@","] setTarget:self];
    [appMenu addItem:[NSMenuItem separatorItem]];
    [appMenu addItemWithTitle:@"Quit" action:@selector(terminate:)
                keyEquivalent:@"q"];
    [appItem setSubmenu:appMenu];
    [bar addItem:appItem];

    NSMenuItem *machineItem = [[NSMenuItem alloc] init];
    NSMenu *machine = [[NSMenu alloc] initWithTitle:@"Machine"];
    [[machine addItemWithTitle:@"Open Cartridge…" action:@selector(openCart:)
                 keyEquivalent:@"o"] setTarget:self];
    [[machine addItemWithTitle:@"Eject Cartridge" action:@selector(ejectCart:)
                 keyEquivalent:@""] setTarget:self];
    [machine addItem:[NSMenuItem separatorItem]];
    [[machine addItemWithTitle:@"Reset Console" action:@selector(resetConsole:)
                 keyEquivalent:@"r"] setTarget:self];
    [[machine addItemWithTitle:@"Reset to CONFIG" action:@selector(resetConfig:)
                 keyEquivalent:@""] setTarget:self];
    [machine addItem:[NSMenuItem separatorItem]];
    [[machine addItemWithTitle:@"Import BIOS…" action:@selector(importBios:)
                 keyEquivalent:@""] setTarget:self];
    [[machine addItemWithTitle:@"Import BIOS from a Folder…"
                        action:@selector(importBiosFolder:)
                 keyEquivalent:@""] setTarget:self];
    [machineItem setSubmenu:machine];
    [bar addItem:machineItem];

    NSMenuItem *viewItem = [[NSMenuItem alloc] init];
    NSMenu *view = [[NSMenu alloc] initWithTitle:@"View"];
    [[view addItemWithTitle:@"Controllers (F9)" action:@selector(toggleControllers:)
              keyEquivalent:@"k"] setTarget:self];
    [[view addItemWithTitle:@"Debugger" action:@selector(showDebugger:)
              keyEquivalent:@"d"] setTarget:self];
    [view addItem:[NSMenuItem separatorItem]];
    NSMenuItem *fs = [view addItemWithTitle:@"Enter Full Screen"
                                     action:@selector(toggleFullScreen:)
                              keyEquivalent:@"f"];
    [fs setKeyEquivalentModifierMask:NSEventModifierFlagCommand | NSEventModifierFlagControl];
    NSMenuItem *tv = [view addItemWithTitle:@"TV Aspect (4:3)"
                                     action:@selector(toggleAspect:)
                              keyEquivalent:@""];
    [tv setTarget:self];
    [tv setState:(colecosession_get_int(_session, "tv_aspect", 1)
                  ? NSControlStateValueOn : NSControlStateValueOff)];
    NSMenuItem *sm = [view addItemWithTitle:@"Smooth Scaling"
                                     action:@selector(toggleSmooth:)
                              keyEquivalent:@""];
    [sm setTarget:self];
    [sm setState:(colecosession_get_int(_session, "smooth", 0)
                  ? NSControlStateValueOn : NSControlStateValueOff)];
    [viewItem setSubmenu:view];
    [bar addItem:viewItem];

    NSMenuItem *fujiItem = [[NSMenuItem alloc] init];
    NSMenu *fuji = [[NSMenu alloc] initWithTitle:@"FujiNet"];
    [[fuji addItemWithTitle:@"Configuration" action:@selector(openWebUI:)
              keyEquivalent:@""] setTarget:self];
    [[fuji addItemWithTitle:@"Console Log"
                     action:@selector(showFujiNetLog:)
              keyEquivalent:@""] setTarget:self];
    [fujiItem setSubmenu:fuji];
    [bar addItem:fujiItem];

    NSMenuItem *helpItem = [[NSMenuItem alloc] init];
    NSMenu *help = [[NSMenu alloc] initWithTitle:@"Help"];
    /* openHelp:, not showHelp: (AppKit's: "Help isn't available") */
    [[help addItemWithTitle:@"FujiNet Go ColecoVision Help" action:@selector(openHelp:)
              keyEquivalent:@"?"] setTarget:self];
    [helpItem setSubmenu:help];
    [bar addItem:helpItem];

    [NSApp setMainMenu:bar];
    [NSApp setHelpMenu:help];
    /* the Help menu's search field finds the Help's sections too */
    [NSApp registerUserInterfaceItemSearchHandler:[COLECOHelpWindow shared]];
}

/* For the window in front: Settings, the debugger's tab ... */
- (void)openHelp:(id)sender
{
    (void)sender;
    [[COLECOHelpWindow shared] showFor:[NSApp keyWindow]];
}

/* ---- settings (SettingsWindow.m) --------------------------------------------- */

- (void)showSettings:(id)sender
{
    (void)sender;
    if (!_settings) {
        __weak ColecoAppDelegate *weakSelf = self;
        _settings = [[ColecoSettingsWindow alloc] initWithSession:_session];
        _settings.onControls = ^(BOOL open) { [weakSelf controls:open]; };
        _settings.onInput = ^{ [weakSelf refreshControllers]; };
        _settings.onWebUI = ^{ [weakSelf openWebUI:nil]; };
        _settings.onImport = ^(BOOL folder) { [weakSelf importRomsFromPanel:folder]; };
        _settings.onRestart = ^{ [weakSelf restartSession]; };
    }
    [_settings show];
}

/* The Settings window's Open Controllers and Reset Controls. */
- (void)controls:(BOOL)open
{
    if (open) {
        [_controllers show];
        return;
    }
    [_controllers refresh];
    [self showToast:@"Default controls restored"];
}

- (void)refreshControllers { [_controllers refresh]; }

- (void)restartSession
{
    if (_terminating) return;
    colecosession_start_opts opts;
    colecosession_settings_flush(_session);
    colecosession_default_opts(_session, &opts);
    colecosession_stop(_session);
    colecosession_start(_session, &opts);
    [_controllers refresh];
}

- (void)windowWillClose:(NSNotification *)note
{
    if (note.object != _logWindow) return;
    [_logTimer invalidate];
    _logTimer = nil;
}

/* ---- actions ------------------------------------------------------------- */

- (void)loadMedia:(NSString *)path
{
    char dest[1024];
    /* A BIOS dump is a ROM, not a cartridge, though it is a .rom or .bin. */
    if (colecosession_media_is_rom([path UTF8String])) {
        [self importRomPaths:@[ path ]];
        return;
    }
    if (colecosession_import_media(_session, [path UTF8String], dest,
                                   sizeof dest) != 0) {
        NSAlert *a = [[NSAlert alloc] init];
        [a setMessageText:@"Import failed"];
        [a setInformativeText:
            [NSString stringWithUTF8String:colecosession_last_error(_session)]];
        [a runModal];
        return;
    }
    if (!colecosession_media_is_cartridge(dest)) {
        NSAlert *a = [[NSAlert alloc] init];
        [a setMessageText:@"Imported"];
        [a setInformativeText:@"Copied to FujiNet's SD folder. "
                               "Mount it from the CONFIG client."];
        [a runModal];
        return;
    }
    colecosession_set_str(_session, "cart_path", dest);
    colecosession_settings_flush(_session);

    colecosession_start_opts o;
    colecosession_default_opts(_session, &o);
    colecosession_stop(_session);
    if (colecosession_start(_session, &o) != 0)
        [self reportRefusal:@"Could not open"
                      error:[NSString stringWithUTF8String:
                                 colecosession_last_error(_session)]];
}

- (void)openCart:(id)sender
{
    (void)sender;
    NSOpenPanel *p = [NSOpenPanel openPanel];
    [p setAllowedFileTypes:@[@"rom", @"col", @"bin"]];
    if ([p runModal] == NSModalResponseOK)
        [self loadMedia:[[p URL] path]];
}

- (void)ejectCart:(id)sender
{
    (void)sender;
    colecosession_set_str(_session, "cart_path", "");
    colecosession_settings_flush(_session);
    colecosession_reset_to_config(_session);
}

- (void)resetConsole:(id)sender { (void)sender; [self runSysaction:COLECO_SYSACT_RESET]; }
- (void)resetConfig:(id)sender { (void)sender; [self runSysaction:COLECO_SYSACT_RESET_CONFIG]; }

/* "Reset Console (F5)": the key bound to a console action now, if any (the
 * Controllers window remaps them). */
- (NSString *)title:(NSString *)base forTarget:(int)target
{
    char key[32];
    const coleco_binding bind = colecosession_binding_get(_session, target);
    if (!bind.keysym || colecosession_keysym_name(bind.keysym, key, (int)sizeof key) <= 0) return base;
    return [NSString stringWithFormat:@"%@ (%s)", base, key];
}

- (BOOL)validateMenuItem:(NSMenuItem *)item
{
    const SEL action = [item action];
    if (action == @selector(resetConsole:))
        [item setTitle:[self title:@"Reset Console" forTarget:COLECO_TARGET_SYSACT(COLECO_SYSACT_RESET)]];
    else if (action == @selector(resetConfig:))
        [item setTitle:[self title:@"Reset to CONFIG" forTarget:COLECO_TARGET_SYSACT(COLECO_SYSACT_RESET_CONFIG)]];
    return YES;
}

/* ---- Import BIOS -----------------------------------------------------------
 * Like the Odyssey 2 and MS-DOS desktops: files (several at once, zips
 * included) or a folder, one result alert, and a power cycle when the import
 * supplied the BIOS the machine was waiting for. */

- (void)alert:(NSString *)title text:(NSString *)text
{
    NSAlert *a = [[NSAlert alloc] init];
    [a setMessageText:title];
    [a setInformativeText:text];
    [a runModal];
}

/* "Import BIOS…" / "Not Now". Choosing Import opens the files chooser. */
- (void)askForRoms:(NSString *)title text:(NSString *)text
{
    NSAlert *a = [[NSAlert alloc] init];
    (void)title;
    [a setMessageText:@"Needs BIOS"];
    [a setInformativeText:text];
    [a addButtonWithTitle:@"Import BIOS…"];
    [a addButtonWithTitle:@"Not Now"];
    a.showsHelp = YES;
    a.delegate = self;
    if ([a runModal] == NSAlertFirstButtonReturn)
        [self importRomsFromPanel:NO];
}

/* A refusal whose text says to import the BIOS gets the offer; anything else
 * is a plain alert. */
- (void)reportRefusal:(NSString *)title error:(NSString *)error
{
    if ([error rangeOfString:@"Import BIOS"].location != NSNotFound)
        [self askForRoms:title text:error];
    else
        [self alert:title text:error];
}

- (void)importRomsFromPanel:(BOOL)folder
{
    NSOpenPanel *p = [NSOpenPanel openPanel];
    p.canChooseDirectories = folder;
    p.canChooseFiles = !folder;
    p.allowsMultipleSelection = !folder;
    p.message = folder
        ? @"Import BIOS from a Folder (MAME's ROM folder works)"
        : @"Import BIOS: OS7.rom, or a zip (MAME's coleco.zip works)";
    if ([p runModal] != NSModalResponseOK) return;

    NSMutableArray<NSString *> *paths = [NSMutableArray array];
    for (NSURL *u in p.URLs)
        [paths addObject:u.path];
    [self importRomPaths:paths];
}

/* Imports every path in turn and says what happened, always. Returns the
 * number of items taken. */
- (int)importRomPaths:(NSArray<NSString *> *)paths
{
    const BOOL wasMissing =
        !colecosession_bios_available(_session) ||
        !colecosession_is_running(_session);
    NSMutableString *log = [NSMutableString string];
    int total = 0;

    for (NSString *path in paths) {
        char msg[2048];
        const int rc = colecosession_rom_import(_session, path.UTF8String,
                                                msg, sizeof msg);
        if (rc > 0) total += rc;
        if (msg[0]) {
            if (log.length) [log appendString:@"\n"];
            [log appendString:[NSString stringWithUTF8String:msg]];
        }
    }
    [_settings refreshRoms];

    if (total > 0 && wasMissing) {
        colecosession_start_opts o;
        colecosession_default_opts(_session, &o);
        colecosession_stop(_session);
        if (colecosession_start(_session, &o) == 0) {
            [log appendString:@"\n\nThe console was power-cycled with the "
                              @"new BIOS."];
        } else {
            [log appendFormat:@"\n\n%s", colecosession_last_error(_session)];
        }
    }
    [self alert:(total > 0 ? @"BIOS Imported" : @"Nothing Imported")
           text:(log.length ? log : @"None of these files is a ROM this app uses.")];
    return total;
}

- (void)importBios:(id)sender
{
    (void)sender;
    [self importRomsFromPanel:NO];
}

- (void)importBiosFolder:(id)sender
{
    (void)sender;
    [self importRomsFromPanel:YES];
}

- (void)toggleControllers:(id)sender
{
    (void)sender;
    [_controllers toggle];
}

- (void)showDebugger:(id)sender
{
    (void)sender;
    [DebuggerWindow showForSession:_session];
}

- (void)toggleAspect:(id)sender
{
    NSMenuItem *item = sender;
    const BOOL on = ([item state] != NSControlStateValueOn);
    [item setState:(on ? NSControlStateValueOn : NSControlStateValueOff)];
    [_display setTvAspect:on];
    colecosession_set_int(_session, "tv_aspect", on ? 1 : 0);
}

- (void)toggleSmooth:(id)sender
{
    NSMenuItem *item = sender;
    const BOOL on = ([item state] != NSControlStateValueOn);
    [item setState:(on ? NSControlStateValueOn : NSControlStateValueOff)];
    [_display setSmooth:on];
    colecosession_set_int(_session, "smooth", on ? 1 : 0);
}

/* ---- FujiNet console log ---------------------------------------------------
 *
 * A live view of the in-process runtime's captured output. This project is a
 * protocol bring-up as much as an emulator -- the cartridge dials into the
 * FujiNet and every transaction is logged -- so being able to watch that
 * without leaving the app is the difference between "it does not work" and
 * knowing which command failed.
 */

- (void)refreshLog:(NSTimer *)timer
{
    (void)timer;
    /* Static: the ring is large and this runs once a second. */
    static char buf[128 * 1024];
    const int n = colecosession_fujinet_copy_log(_session, buf, sizeof buf);
    NSScrollView *scroll = (NSScrollView *)_logView.enclosingScrollView;
    /* Follow the tail only while the reader is already at the bottom;
     * scrolling up to read something must not be yanked away a second
     * later. */
    const BOOL atEnd =
        !scroll || (NSMaxY(scroll.contentView.documentVisibleRect) >=
                    NSMaxY(((NSView *)scroll.documentView).frame) - 4.0);

    [_logView setString:(n > 0 ? [NSString stringWithUTF8String:buf]
                               : @"(no FujiNet output yet)")];
    if (atEnd)
        [_logView scrollRangeToVisible:NSMakeRange(_logView.string.length, 0)];
}

/* The alert's Help button opens the nobios topic. */
- (BOOL)alertShowHelp:(NSAlert *)alert
{
    (void)alert;
    [[COLECOHelpWindow shared] showAt:@"nobios"];
    return YES;
}

- (void)showFujiNetLog:(id)sender
{
    (void)sender;
    if (colecosession_fujinet_external(_session)) {
        NSAlert *a = [[NSAlert alloc] init];
        [a setMessageText:@"FujiNet is external"];
        [a setInformativeText:@"Its console output is in the process that "
                              @"is running it."];
        [a runModal];
        return;
    }
    if (_logWindow) {
        [_logWindow makeKeyAndOrderFront:nil];
        return;
    }

    NSScrollView *scroll =
        [[NSScrollView alloc] initWithFrame:NSMakeRect(0, 36, 820, 524)];
    scroll.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    scroll.hasVerticalScroller = YES;
    scroll.autohidesScrollers = NO;

    _logView = [[NSTextView alloc] initWithFrame:scroll.bounds];
    _logView.editable = NO;
    _logView.richText = NO;
    _logView.font = [NSFont monospacedSystemFontOfSize:11
                                                weight:NSFontWeightRegular];
    _logView.autoresizingMask = NSViewWidthSizable;
    scroll.documentView = _logView;

    _logWindow = [[NSWindow alloc]
        initWithContentRect:NSMakeRect(0, 0, 820, 560)
                  styleMask:NSWindowStyleMaskTitled |
                            NSWindowStyleMaskClosable |
                            NSWindowStyleMaskMiniaturizable |
                            NSWindowStyleMaskResizable
                    backing:NSBackingStoreBuffered
                      defer:NO];
    _logWindow.title = @"FujiNet Console Log";
    _logWindow.releasedWhenClosed = NO;
    _logWindow.delegate = self;
    {
        /* the log over a strip with the Help button */
        NSView *box = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 820, 560)];
        NSButton *help = COLECOHelpButton(@"fujilog");
        [help setFrameOrigin:NSMakePoint(10, 6)];
        help.autoresizingMask = NSViewMaxXMargin | NSViewMaxYMargin;
        [box addSubview:scroll];
        [box addSubview:help];
        _logWindow.contentView = box;
    }
    COLECOSetHelpContext(_logWindow, @"fujilog");
    [_logWindow center];

    _logTimer = [NSTimer scheduledTimerWithTimeInterval:1.0
                                                 target:self
                                               selector:@selector(refreshLog:)
                                               userInfo:nil
                                                repeats:YES];
    [self refreshLog:nil];
    [_logWindow makeKeyAndOrderFront:nil];
}

- (void)openWebUI:(id)sender
{
    (void)sender;
    if (colecosession_fujinet_external(_session)) {
        NSAlert *a = [[NSAlert alloc] init];
        [a setMessageText:@"FujiNet is external"];
        [a setInformativeText:@"Use the web UI of the FujiNet instance this "
                              @"app dials."];
        [a runModal];
        return;
    }
    if (!colecosession_fujinet_running(_session)) {
        NSAlert *a = [[NSAlert alloc] init];
        [a setMessageText:@"FujiNet is not running"];
        [a runModal];
        return;
    }
    [[NSWorkspace sharedWorkspace] openURL:
        [NSURL URLWithString:
            [NSString stringWithUTF8String:
                colecosession_fujinet_webui_url(_session)]]];
}

/* ---- drag and drop ------------------------------------------------------- */

- (NSDragOperation)draggingEntered:(id<NSDraggingInfo>)sender
{
    (void)sender;
    return NSDragOperationCopy;
}

- (BOOL)performDragOperation:(id<NSDraggingInfo>)sender
{
    NSArray *urls = [[sender draggingPasteboard]
        readObjectsForClasses:@[[NSURL class]] options:nil];
    if ([urls count] == 0) return NO;
    /* ROMs first and together, under one report; then the first thing that
     * is not a ROM is opened as before. */
    NSMutableArray<NSString *> *roms = [NSMutableArray array];
    NSString *other = nil;
    for (NSURL *u in urls) {
        NSString *path = [u path];
        if (!path) continue;
        if (colecosession_media_is_rom(path.UTF8String))
            [roms addObject:path];
        else if (!other)
            other = path;
    }
    if (roms.count) [self importRomPaths:roms];
    if (other) [self loadMedia:other];
    return roms.count || other;
}
@end
