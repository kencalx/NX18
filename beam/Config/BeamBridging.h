// NX 18 Beam's C imports (SWIFT_OBJC_BRIDGING_HEADER in Beam.xcconfig): the touch controls' default layout table and geometry, the very header the iPhone and iPad apps draw
// their controls by (DmGamepad.m), so the touch layout editor on a game's page (Views/TouchLayoutCanvas.swift) places every control exactly where the phone does. Pure C on
// Core Graphics' types; Beam calls only its inline functions (tl_default_at, tl_geo_make, tl_default_center, tl_point, tl_fraction, tl_full_only)
#include "../../dm/ios/Sources/TouchLayout.h"
