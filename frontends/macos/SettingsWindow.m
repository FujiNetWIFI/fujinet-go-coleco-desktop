/*
 * ColecoSettingsWindow -- see SettingsWindow.h.
 *
 * Same keys and defaults as the other frontends' Preferences, so a machine
 * configured in one comes up the same in another. colecosession_default_opts()
 * reads nearly every option when the session starts, so what changes here is
 * collected into one restart when the window closes; only the controller a
 * gamepad plays on and an imported BIOS do not wait for it.
 *
 * Copyright (C) 2026 Thomas Cherryhomes
 * SPDX-License-Identifier: GPL-3.0-or-later
 */

#import "SettingsWindow.h"

#import "help/HelpWindow.h"

FUJI_SETTINGS_STORE(store, colecosession);
FUJI_SETTINGS_PADS(pads, colecosession);
FUJI_SETTINGS_ROMS(roms, colecosession);

@implementation ColecoSettingsWindow {
    colecosession *_session;
}

+ (NSArray<NSString *> *)paneNames
{
    return @[ @"Machine", @"Audio", @"Input", @"FujiNet", @"ROMs" ];
}

- (instancetype)initWithSession:(colecosession *)session
{
    self = [super initWithSession:session store:&store pads:&pads];
    if (!self) return nil;
    _session = session;
    return self;
}

- (NSButton *)helpButton { return COLECOHelpButton(nil); }
- (void)setHelpContext:(NSString *)context { COLECOSetHelpContext(self.window, context); }
- (void)resetBindings { colecosession_bindings_reset(_session); }

- (NSView *)buildMachinePane
{
    FujiSettingsForm *form = [self form];
    [form addLabel:nil control:[self box:@"Super Game Module" key:@"sgm" fallback:1]];
    [form addLabel:@"Palette" control:[self popUp:@[ @"Default (TMS9928A)", @"Palette 2",
                                                     @"Palette 3", @"Palette 4" ]
                                              key:@"palette" fallback:0]];
    [form addNote:@"These restart the session when this window closes."];
    return form;
}

- (NSView *)buildInputPane
{
    FujiSettingsForm *form = [self form];
    [form addLabel:nil control:[self box:@"Enable gamepads" key:@"enable_gamepad" fallback:1]];
    [form addLabel:nil control:[self box:@"Swap controller buttons" key:@"swap_buttons" fallback:0]];
    [form addNote:@"These restart the session when this window closes."];
    [form beginGroup];
    [self addPads:@[ @"Automatic", @"Controller 1", @"Controller 2" ] label:@"Plays on" into:form];
    [form addNote:@"Applies at once."];
    [form beginGroup];
    [self addControlsInto:form];
    return form;
}

- (NSView *)buildRomsPane
{
    FujiSettingsForm *form = [self form];
    [form addNote:@"The ColecoVision BIOS is copyrighted, so none comes with the app. Nothing runs "
                  @"without it."];
    [form beginGroup];
    [self addRoms:&roms path:colecosession_roms_path(_session) into:form];
    const coleco_rom_item *item = colecosession_rom_item(0);
    [form addNote:[NSString stringWithFormat:@"%s \u00b7 %u bytes \u00b7 CRC-32 %08X",
                      item->file, item->size, item->crc]];
    [form beginGroup];
    [form addNote:@"A file, a zip (MAME's coleco.zip works) or a folder, recognised by size and "
                  @"checksum. Takes effect at the next power cycle."];
    return form;
}

- (NSView *)buildPane:(NSString *)name
{
    if ([name isEqual:@"Machine"]) return [self buildMachinePane];
    if ([name isEqual:@"Audio"]) return [self audioPaneWithVolume:NO];
    if ([name isEqual:@"Input"]) return [self buildInputPane];
    if ([name isEqual:@"FujiNet"]) return [self fujiNetPane:@"127.0.0.1:11502"];
    return [self buildRomsPane];
}
@end
