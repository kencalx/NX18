// The C and Objective-C functions Launcher.swift, GameMenu.swift and TouchLayoutEditor.swift call (CloudSaves.h, DmGameMenu.h, TouchLayout.h, save_sync.h's report before Play). project.yml points SWIFT_OBJC_BRIDGING_HEADER here.
#import "CloudSaves.h"
#import "DmGameMenu.h"
#import "DmCapture.h"   // the in-game menu's Take Screenshot
#import "DmVitals.h"   // the in-game menu header's Vitals line (GameMenuPanel.swift)
#include "TouchLayout.h"   // the touch layout editor (TouchLayoutEditor.swift): the default layout table, the layout struct DmGamepad.m reads, the editor's calls into the pad
#include "save_sync.h"
