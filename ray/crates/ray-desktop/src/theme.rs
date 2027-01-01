//! NX18 Ray Desktop design system & custom `egui` widgets matching Mac `NX 18 Beam` X3:
//! - Obsidian split-rail surface hierarchy, subtle hairlines, and grouped form cards
//! - Vector-painted geometric icons (crisp at every DPI, never missing OS emoji glyphs)
//! - Animated pill toggles, capsule segmented controls, cyan-to-coral gradient progress bar,
//!   and high-contrast action buttons.

use eframe::egui::{
    self, Align2, Color32, CornerRadius, FontFamily, FontId, Margin, Pos2, Rect, Response, Sense,
    Stroke, StrokeKind, TextStyle, Vec2,
};

pub const BG_SIDEBAR: Color32 = Color32::from_rgba_premultiplied(6, 9, 15, 180);
pub const BG_CANVAS: Color32 = Color32::from_rgb(13, 17, 24);
pub const BG_HEADER: Color32 = Color32::from_rgba_premultiplied(8, 11, 18, 170);
pub const BG_CARD: Color32 = Color32::from_rgba_premultiplied(15, 21, 31, 204);
pub const BG_ELEVATED: Color32 = Color32::from_rgba_premultiplied(25, 33, 49, 218);
pub const BG_INPUT: Color32 = Color32::from_rgba_premultiplied(10, 13, 21, 222);

pub const BORDER_SUBTLE: Color32 = Color32::from_rgba_premultiplied(22, 22, 22, 22);
pub const BORDER_STRONG: Color32 = Color32::from_rgba_premultiplied(44, 44, 44, 44);

pub const RAY_CYAN: Color32 = Color32::from_rgb(0, 200, 255);
pub const RAY_CORAL: Color32 = Color32::from_rgb(255, 75, 99);
pub const STATUS_GREEN: Color32 = Color32::from_rgb(52, 211, 153);
pub const STATUS_AMBER: Color32 = Color32::from_rgb(251, 191, 36);

pub const TEXT_PRIMARY: Color32 = Color32::from_rgb(241, 245, 249);
pub const TEXT_MUTED: Color32 = Color32::from_rgb(148, 163, 184);
pub const TEXT_DIM: Color32 = Color32::from_rgb(100, 116, 139);
pub const INK_ON_CYAN: Color32 = Color32::from_rgb(7, 13, 20);

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum NavIcon {
    Stream,
    Carts,
    Server,
    Friends,
    Settings,
    Play,
    Search,
    Check,
    Alert,
    Folder,
    Link,
}

/// Applies the unified NX18 Ray dark visual theme and typography scale.
pub fn apply_ray_theme(ctx: &egui::Context) {
    let mut visuals = egui::Visuals::dark();
    visuals.panel_fill = BG_CANVAS;
    visuals.window_fill = BG_CARD;
    visuals.extreme_bg_color = BG_INPUT;
    visuals.faint_bg_color = BG_CARD;
    visuals.window_corner_radius = CornerRadius::same(12);
    visuals.menu_corner_radius = CornerRadius::same(10);
    visuals.window_stroke = Stroke::new(1.0_f32, BORDER_SUBTLE);

    let r9 = CornerRadius::same(9);
    visuals.widgets.noninteractive.bg_fill = BG_CARD;
    visuals.widgets.noninteractive.weak_bg_fill = BG_CARD;
    visuals.widgets.noninteractive.bg_stroke = Stroke::new(1.0_f32, BORDER_SUBTLE);
    visuals.widgets.noninteractive.fg_stroke = Stroke::new(1.0_f32, TEXT_PRIMARY);
    visuals.widgets.noninteractive.corner_radius = r9;

    visuals.widgets.inactive.bg_fill = BG_ELEVATED;
    visuals.widgets.inactive.weak_bg_fill = BG_ELEVATED;
    visuals.widgets.inactive.bg_stroke = Stroke::new(1.0_f32, BORDER_SUBTLE);
    visuals.widgets.inactive.fg_stroke = Stroke::new(1.0_f32, TEXT_PRIMARY);
    visuals.widgets.inactive.corner_radius = r9;

    let hover_bg = Color32::from_rgb(36, 46, 66);
    visuals.widgets.hovered.bg_fill = hover_bg;
    visuals.widgets.hovered.weak_bg_fill = hover_bg;
    visuals.widgets.hovered.bg_stroke = Stroke::new(1.0_f32, RAY_CYAN.gamma_multiply(0.65));
    visuals.widgets.hovered.fg_stroke = Stroke::new(1.0_f32, Color32::WHITE);
    visuals.widgets.hovered.corner_radius = r9;

    let active_bg = Color32::from_rgb(42, 54, 78);
    visuals.widgets.active.bg_fill = active_bg;
    visuals.widgets.active.weak_bg_fill = active_bg;
    visuals.widgets.active.bg_stroke = Stroke::new(1.0_f32, RAY_CYAN);
    visuals.widgets.active.fg_stroke = Stroke::new(1.0_f32, Color32::WHITE);
    visuals.widgets.active.corner_radius = r9;

    visuals.widgets.open.bg_fill = active_bg;
    visuals.widgets.open.weak_bg_fill = active_bg;
    visuals.widgets.open.bg_stroke = Stroke::new(1.0_f32, RAY_CYAN);
    visuals.widgets.open.fg_stroke = Stroke::new(1.0_f32, Color32::WHITE);
    visuals.widgets.open.corner_radius = r9;

    visuals.selection.bg_fill = Color32::from_rgba_unmultiplied(0, 200, 255, 50);
    visuals.selection.stroke = Stroke::new(1.0_f32, RAY_CYAN);

    ctx.set_visuals(visuals);

    let mut style = (*ctx.style()).clone();
    style.spacing.item_spacing = Vec2::new(10.0, 8.0);
    style.spacing.button_padding = Vec2::new(12.0, 7.0);
    style.spacing.indent = 16.0;
    style.spacing.combo_height = 240.0;
    style.spacing.scroll.bar_width = 7.0;
    style.text_styles.insert(TextStyle::Heading, FontId::new(19.0, FontFamily::Proportional));
    style.text_styles.insert(TextStyle::Body, FontId::new(13.5, FontFamily::Proportional));
    style.text_styles.insert(TextStyle::Button, FontId::new(13.0, FontFamily::Proportional));
    style.text_styles.insert(TextStyle::Monospace, FontId::new(12.5, FontFamily::Monospace));
    style.text_styles.insert(TextStyle::Small, FontId::new(11.5, FontFamily::Proportional));
    ctx.set_style(style);
}

/// Vector-painted geometric icon (DPI-independent, never depends on OS emoji fonts).
pub fn paint_icon(painter: &egui::Painter, rect: Rect, icon: NavIcon, color: Color32) {
    let c = rect.center();
    let s = rect.width().min(rect.height());
    let stroke = Stroke::new((s * 0.11).clamp(1.3, 2.0), color);

    match icon {
        NavIcon::Stream => {
            let screen = Rect::from_center_size(c - Vec2::new(0.0, s * 0.06), Vec2::new(s * 0.78, s * 0.54));
            painter.rect_stroke(screen, 2.5, stroke, StrokeKind::Middle);
            let tri = vec![
                Pos2::new(c.x - s * 0.10, c.y - s * 0.18),
                Pos2::new(c.x - s * 0.10, c.y + s * 0.06),
                Pos2::new(c.x + s * 0.15, c.y - s * 0.06),
            ];
            painter.add(egui::Shape::convex_polygon(tri, color, Stroke::NONE));
            let base_y = c.y + s * 0.34;
            painter.line_segment(
                [Pos2::new(c.x - s * 0.22, base_y), Pos2::new(c.x + s * 0.22, base_y)],
                stroke,
            );
        }
        NavIcon::Carts => {
            let body = Rect::from_center_size(c, Vec2::new(s * 0.64, s * 0.76));
            painter.rect_stroke(body, 2.5, stroke, StrokeKind::Middle);
            let label = Rect::from_min_max(
                Pos2::new(body.left() + s * 0.12, body.top() + s * 0.12),
                Pos2::new(body.right() - s * 0.12, body.bottom() - s * 0.26),
            );
            painter.rect_filled(label, 1.5, color.gamma_multiply(0.35));
            let pin_y = body.bottom() - s * 0.12;
            painter.line_segment(
                [Pos2::new(body.left() + s * 0.14, pin_y), Pos2::new(body.right() - s * 0.14, pin_y)],
                stroke,
            );
        }
        NavIcon::Server => {
            for dy in [-0.20f32, 0.18f32] {
                let r = Rect::from_center_size(
                    Pos2::new(c.x, c.y + s * dy),
                    Vec2::new(s * 0.74, s * 0.28),
                );
                painter.rect_stroke(r, 2.5, stroke, StrokeKind::Middle);
                painter.circle_filled(Pos2::new(r.left() + s * 0.14, r.center().y), s * 0.055, color);
                painter.line_segment(
                    [
                        Pos2::new(r.left() + s * 0.28, r.center().y),
                        Pos2::new(r.right() - s * 0.12, r.center().y),
                    ],
                    stroke,
                );
            }
        }
        NavIcon::Friends => {
            let head = Pos2::new(c.x - s * 0.10, c.y - s * 0.17);
            painter.circle_stroke(head, s * 0.15, stroke);
            let sh_y = c.y + s * 0.26;
            painter.line_segment(
                [Pos2::new(c.x - s * 0.36, sh_y), Pos2::new(c.x + s * 0.16, sh_y)],
                stroke,
            );
            painter.line_segment(
                [Pos2::new(c.x - s * 0.36, sh_y), Pos2::new(c.x - s * 0.24, c.y + s * 0.06)],
                stroke,
            );
            painter.line_segment(
                [Pos2::new(c.x + s * 0.16, sh_y), Pos2::new(c.x + s * 0.04, c.y + s * 0.06)],
                stroke,
            );
            painter.line_segment(
                [Pos2::new(c.x - s * 0.24, c.y + s * 0.06), Pos2::new(c.x + s * 0.04, c.y + s * 0.06)],
                stroke,
            );
            // Second silhouette peek on right
            painter.circle_stroke(Pos2::new(c.x + s * 0.22, c.y - s * 0.12), s * 0.11, stroke);
            painter.line_segment(
                [Pos2::new(c.x + s * 0.22, c.y + s * 0.08), Pos2::new(c.x + s * 0.38, c.y + s * 0.24)],
                stroke,
            );
        }
        NavIcon::Settings => {
            for (dy, knob_x) in [(-0.24f32, -0.14f32), (0.0, 0.16), (0.24, -0.06)] {
                let y = c.y + s * dy;
                painter.line_segment(
                    [Pos2::new(c.x - s * 0.36, y), Pos2::new(c.x + s * 0.36, y)],
                    stroke,
                );
                painter.circle_filled(Pos2::new(c.x + s * knob_x, y), s * 0.095, color);
            }
        }
        NavIcon::Play => {
            let tri = vec![
                Pos2::new(c.x - s * 0.22, c.y - s * 0.30),
                Pos2::new(c.x - s * 0.22, c.y + s * 0.30),
                Pos2::new(c.x + s * 0.32, c.y),
            ];
            painter.add(egui::Shape::convex_polygon(tri, color, Stroke::NONE));
        }
        NavIcon::Search => {
            let gc = Pos2::new(c.x - s * 0.08, c.y - s * 0.08);
            let r = s * 0.24;
            painter.circle_stroke(gc, r, stroke);
            painter.line_segment(
                [
                    Pos2::new(gc.x + r * 0.72, gc.y + r * 0.72),
                    Pos2::new(c.x + s * 0.34, c.y + s * 0.34),
                ],
                stroke,
            );
        }
        NavIcon::Check => {
            let p0 = Pos2::new(c.x - s * 0.30, c.y + s * 0.02);
            let p1 = Pos2::new(c.x - s * 0.08, c.y + s * 0.24);
            let p2 = Pos2::new(c.x + s * 0.32, c.y - s * 0.22);
            painter.line_segment([p0, p1], stroke);
            painter.line_segment([p1, p2], stroke);
        }
        NavIcon::Alert => {
            let top = Pos2::new(c.x, c.y - s * 0.34);
            let bl = Pos2::new(c.x - s * 0.34, c.y + s * 0.28);
            let br = Pos2::new(c.x + s * 0.34, c.y + s * 0.28);
            painter.line_segment([top, bl], stroke);
            painter.line_segment([bl, br], stroke);
            painter.line_segment([br, top], stroke);
            painter.line_segment(
                [Pos2::new(c.x, c.y - s * 0.12), Pos2::new(c.x, c.y + s * 0.08)],
                stroke,
            );
            painter.circle_filled(Pos2::new(c.x, c.y + s * 0.18), s * 0.055, color);
        }
        NavIcon::Folder => {
            let body = Rect::from_min_max(
                Pos2::new(c.x - s * 0.36, c.y - s * 0.14),
                Pos2::new(c.x + s * 0.36, c.y + s * 0.30),
            );
            painter.rect_stroke(body, 2.0, stroke, StrokeKind::Middle);
            painter.line_segment(
                [
                    Pos2::new(body.left(), body.top()),
                    Pos2::new(body.left() + s * 0.06, body.top() - s * 0.14),
                ],
                stroke,
            );
            painter.line_segment(
                [
                    Pos2::new(body.left() + s * 0.06, body.top() - s * 0.14),
                    Pos2::new(body.left() + s * 0.30, body.top() - s * 0.14),
                ],
                stroke,
            );
            painter.line_segment(
                [
                    Pos2::new(body.left() + s * 0.30, body.top() - s * 0.14),
                    Pos2::new(body.left() + s * 0.38, body.top()),
                ],
                stroke,
            );
        }
        NavIcon::Link => {
            let r1 = Rect::from_center_size(Pos2::new(c.x - s * 0.14, c.y), Vec2::new(s * 0.38, s * 0.24));
            let r2 = Rect::from_center_size(Pos2::new(c.x + s * 0.14, c.y), Vec2::new(s * 0.38, s * 0.24));
            painter.rect_stroke(r1, 5.0, stroke, StrokeKind::Middle);
            painter.rect_stroke(r2, 5.0, stroke, StrokeKind::Middle);
        }
    }
}

pub fn sidebar_group_label(ui: &mut egui::Ui, label: &str) {
    ui.add_space(6.0);
    ui.label(
        egui::RichText::new(label)
            .size(10.5)
            .strong()
            .color(TEXT_DIM),
    );
    ui.add_space(2.0);
}

#[allow(dead_code)]
pub fn sidebar_nav_item(
    ui: &mut egui::Ui,
    selected: bool,
    accent: Color32,
    icon: NavIcon,
    title: &str,
    subtitle: &str,
    badge: Option<&str>,
) -> Response {
    sidebar_nav_item_sized(ui, selected, accent, icon, title, subtitle, badge, 48.0)
}

pub fn sidebar_nav_item_sized(
    ui: &mut egui::Ui,
    selected: bool,
    accent: Color32,
    icon: NavIcon,
    title: &str,
    subtitle: &str,
    badge: Option<&str>,
    row_height: f32,
) -> Response {
    let w = ui.available_width();
    let h = row_height.max(36.0);
    let (rect, resp) = ui.allocate_exact_size(Vec2::new(w, h), Sense::click());
    if ui.is_rect_visible(rect) {
        let p = ui.painter();
        if selected {
            p.rect(
                rect,
                CornerRadius::same(10),
                accent.gamma_multiply(0.18),
                Stroke::new(1.0_f32, accent.gamma_multiply(0.50)),
                StrokeKind::Inside,
            );
        } else if resp.hovered() {
            p.rect_filled(rect, CornerRadius::same(10), Color32::from_rgba_unmultiplied(255, 255, 255, 11));
        }

        // Circular icon badge
        let badge_r = if h < 44.0 { 11.5 } else { 13.0 };
        let icon_center = Pos2::new(rect.left() + 20.0, rect.center().y);
        let badge_fill = if selected { accent } else { accent.gamma_multiply(0.16) };
        let icon_fg = if selected {
            if accent == RAY_CYAN { INK_ON_CYAN } else { Color32::WHITE }
        } else {
            accent
        };
        p.circle_filled(icon_center, badge_r, badge_fill);
        paint_icon(
            p,
            Rect::from_center_size(icon_center, Vec2::splat(if h < 44.0 { 13.5 } else { 15.0 })),
            icon,
            icon_fg,
        );

        let text_x = rect.left() + 40.0;
        let max_text_right = if badge.is_some() { rect.right() - 46.0 } else { rect.right() - 8.0 };
        let clip_rect = Rect::from_min_max(
            Pos2::new(text_x, rect.top()),
            Pos2::new(max_text_right.max(text_x + 20.0), rect.bottom()),
        );
        let cp = p.with_clip_rect(clip_rect);
        cp.text(
            Pos2::new(text_x, rect.top() + h * 0.33),
            Align2::LEFT_CENTER,
            title,
            FontId::new(if h < 44.0 { 12.5 } else { 13.0 }, FontFamily::Proportional),
            if selected { Color32::WHITE } else { TEXT_PRIMARY },
        );
        cp.text(
            Pos2::new(text_x, rect.top() + h * 0.69),
            Align2::LEFT_CENTER,
            subtitle,
            FontId::new(if h < 44.0 { 10.2 } else { 11.0 }, FontFamily::Proportional),
            TEXT_MUTED,
        );

        if let Some(b) = badge {
            let galley = p.layout_no_wrap(
                b.to_string(),
                FontId::new(10.5, FontFamily::Proportional),
                accent,
            );
            let pw = (galley.size().x + 12.0).max(22.0);
            let pill = Rect::from_center_size(
                Pos2::new(rect.right() - pw * 0.5 - 8.0, rect.center().y),
                Vec2::new(pw, 18.0),
            );
            p.rect(
                pill,
                CornerRadius::same(9),
                accent.gamma_multiply(0.18),
                Stroke::new(1.0_f32, accent.gamma_multiply(0.45)),
                StrokeKind::Inside,
            );
            p.galley(
                Pos2::new(pill.center().x - galley.size().x * 0.5, pill.center().y - galley.size().y * 0.5),
                galley,
                accent,
            );
        }
    }
    resp.on_hover_cursor(egui::CursorIcon::PointingHand)
}

pub fn detail_header(
    ui: &mut egui::Ui,
    icon: NavIcon,
    accent: Color32,
    title: &str,
    subtitle: &str,
    right_add: impl FnOnce(&mut egui::Ui),
) {
    let avail = ui.available_width();
    if avail < 740.0 {
        ui.vertical(|ui| {
            ui.spacing_mut().item_spacing.y = 4.0;
            ui.horizontal(|ui| {
                let (badge_rect, _) = ui.allocate_exact_size(Vec2::splat(30.0), Sense::hover());
                ui.painter().circle_filled(badge_rect.center(), 15.0, accent.gamma_multiply(0.16));
                paint_icon(
                    ui.painter(),
                    Rect::from_center_size(badge_rect.center(), Vec2::splat(16.0)),
                    icon,
                    accent,
                );
                ui.vertical(|ui| {
                    ui.spacing_mut().item_spacing.y = 1.0;
                    ui.set_max_width((avail - 44.0).max(120.0));
                    ui.add(
                        egui::Label::new(
                            egui::RichText::new(title).size(15.0).strong().color(TEXT_PRIMARY),
                        )
                        .truncate(),
                    );
                    ui.add(
                        egui::Label::new(egui::RichText::new(subtitle).size(11.0).color(TEXT_MUTED))
                            .truncate(),
                    );
                });
            });
            ui.horizontal_wrapped(|ui| {
                ui.spacing_mut().item_spacing = Vec2::new(6.0, 6.0);
                right_add(ui);
            });
        });
    } else {
        let left_max = (avail - 340.0).max(200.0);
        ui.horizontal(|ui| {
            let (badge_rect, _) = ui.allocate_exact_size(Vec2::splat(32.0), Sense::hover());
            ui.painter().circle_filled(badge_rect.center(), 16.0, accent.gamma_multiply(0.16));
            paint_icon(
                ui.painter(),
                Rect::from_center_size(badge_rect.center(), Vec2::splat(17.0)),
                icon,
                accent,
            );
            ui.vertical(|ui| {
                ui.spacing_mut().item_spacing.y = 1.0;
                ui.set_max_width(left_max);
                ui.add(
                    egui::Label::new(
                        egui::RichText::new(title).size(15.5).strong().color(TEXT_PRIMARY),
                    )
                    .truncate(),
                );
                ui.add(
                    egui::Label::new(egui::RichText::new(subtitle).size(11.5).color(TEXT_MUTED))
                        .truncate(),
                );
            });
            ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                right_add(ui);
            });
        });
    }
}

pub fn section_card(ui: &mut egui::Ui, heading: Option<&str>, add: impl FnOnce(&mut egui::Ui)) {
    if let Some(h) = heading {
        ui.label(egui::RichText::new(h).size(11.0).strong().color(TEXT_DIM));
        ui.add_space(4.0);
    }
    egui::Frame::NONE
        .fill(BG_CARD)
        .corner_radius(CornerRadius::same(12))
        .stroke(Stroke::new(1.0_f32, BORDER_SUBTLE))
        .inner_margin(Margin::same(16))
        .show(ui, |ui| {
            ui.set_width(ui.available_width());
            add(ui);
        });
}

pub fn card_divider(ui: &mut egui::Ui) {
    ui.add_space(6.0);
    let (rect, _) = ui.allocate_exact_size(Vec2::new(ui.available_width(), 1.0), Sense::hover());
    ui.painter().rect_filled(rect, 0.0, BORDER_SUBTLE);
    ui.add_space(6.0);
}

pub fn setting_row(
    ui: &mut egui::Ui,
    title: &str,
    subtitle: &str,
    right_add: impl FnOnce(&mut egui::Ui),
) {
    let _ = setting_row_focused(ui, false, title, subtitle, right_add);
}

pub fn setting_row_focused(
    ui: &mut egui::Ui,
    focused: bool,
    title: &str,
    subtitle: &str,
    right_add: impl FnOnce(&mut egui::Ui),
) -> Rect {
    let frame = if focused {
        egui::Frame::NONE
            .fill(RAY_CYAN.gamma_multiply(0.10))
            .corner_radius(CornerRadius::same(10))
            .stroke(Stroke::new(1.5_f32, RAY_CYAN))
            .inner_margin(Margin::symmetric(8, 6))
    } else {
        egui::Frame::NONE.inner_margin(Margin::symmetric(4, 2))
    };
    let inner = frame.show(ui, |ui| {
        ui.set_width(ui.available_width());
        let avail = ui.available_width();
        if avail < 620.0 {
            ui.vertical(|ui| {
                ui.spacing_mut().item_spacing.y = 4.0;
                ui.label(egui::RichText::new(title).size(13.5).strong().color(TEXT_PRIMARY));
                if !subtitle.is_empty() {
                    ui.label(egui::RichText::new(subtitle).size(11.5).color(TEXT_MUTED));
                }
                ui.horizontal_wrapped(|ui| {
                    ui.spacing_mut().item_spacing = Vec2::new(6.0, 6.0);
                    right_add(ui);
                });
            });
        } else {
            let left_max = (avail - 260.0).max(180.0);
            ui.horizontal(|ui| {
                ui.vertical(|ui| {
                    ui.set_max_width(left_max);
                    ui.spacing_mut().item_spacing.y = 2.0;
                    ui.label(egui::RichText::new(title).size(13.5).strong().color(TEXT_PRIMARY));
                    if !subtitle.is_empty() {
                        ui.label(egui::RichText::new(subtitle).size(11.5).color(TEXT_MUTED));
                    }
                });
                ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                    right_add(ui);
                });
            });
        }
    });
    inner.response.rect
}

/// Paints a crisp cyan controller focus glow around a card or button.
pub fn paint_focus_ring(painter: &egui::Painter, rect: Rect, corner_radius: u8) {
    painter.rect_stroke(
        rect.expand(2.0),
        CornerRadius::same(corner_radius.saturating_add(2)),
        Stroke::new(3.0_f32, RAY_CYAN.gamma_multiply(0.24)),
        StrokeKind::Outside,
    );
    painter.rect_stroke(
        rect,
        CornerRadius::same(corner_radius),
        Stroke::new(2.0_f32, RAY_CYAN),
        StrokeKind::Inside,
    );
}

/// Renders compact controller keycap prompts (e.g. `A Play · B Back · LB/RB Tabs`).
pub fn controller_hint_bar(ui: &mut egui::Ui, hints: &[(&str, &str)]) {
    ui.horizontal_wrapped(|ui| {
        ui.spacing_mut().item_spacing = Vec2::new(10.0, 4.0);
        for &(key, label) in hints {
            ui.horizontal(|ui| {
                ui.spacing_mut().item_spacing.x = 5.0;
                egui::Frame::NONE
                    .fill(BG_ELEVATED)
                    .corner_radius(CornerRadius::same(5))
                    .stroke(Stroke::new(1.0_f32, RAY_CYAN.gamma_multiply(0.55)))
                    .inner_margin(Margin::symmetric(6, 2))
                    .show(ui, |ui| {
                        ui.label(
                            egui::RichText::new(key)
                                .size(10.5)
                                .strong()
                                .monospace()
                                .color(RAY_CYAN),
                        );
                    });
                ui.label(egui::RichText::new(label).size(11.0).color(TEXT_MUTED));
            });
        }
    });
}

pub fn ios_toggle(ui: &mut egui::Ui, on: &mut bool) -> Response {
    let desired = Vec2::new(40.0, 22.0);
    let (rect, mut resp) = ui.allocate_exact_size(desired, Sense::click());
    if resp.clicked() {
        *on = !*on;
        resp.mark_changed();
    }
    if ui.is_rect_visible(rect) {
        let t = ui.ctx().animate_bool_responsive(resp.id, *on);
        let radius = rect.height() * 0.5;
        let track_fill = if *on {
            RAY_CYAN
        } else {
            BG_ELEVATED
        };
        let border = if *on {
            Stroke::NONE
        } else if resp.hovered() {
            Stroke::new(1.0_f32, BORDER_STRONG)
        } else {
            Stroke::new(1.0_f32, BORDER_SUBTLE)
        };
        ui.painter().rect(rect, radius, track_fill, border, StrokeKind::Inside);
        let knob_x = egui::lerp((rect.left() + radius)..=(rect.right() - radius), t);
        let knob_center = Pos2::new(knob_x, rect.center().y);
        ui.painter().circle_filled(knob_center, radius - 2.5, Color32::WHITE);
    }
    resp.on_hover_cursor(egui::CursorIcon::PointingHand)
}

pub fn segmented_pills<T: Copy + PartialEq>(
    ui: &mut egui::Ui,
    id_salt: &str,
    current: &mut T,
    options: &[(T, &str)],
) -> bool {
    let mut changed = false;
    ui.push_id(id_salt, |ui| {
        egui::Frame::NONE
            .fill(BG_INPUT)
            .corner_radius(CornerRadius::same(10))
            .stroke(Stroke::new(1.0_f32, BORDER_SUBTLE))
            .inner_margin(Margin::same(3))
            .show(ui, |ui| {
                ui.horizontal(|ui| {
                    ui.spacing_mut().item_spacing.x = 3.0;
                    for &(val, label) in options {
                        let active = *current == val;
                        let fill = if active {
                            RAY_CYAN.gamma_multiply(0.22)
                        } else {
                            Color32::TRANSPARENT
                        };
                        let stroke = if active {
                            Stroke::new(1.0_f32, RAY_CYAN.gamma_multiply(0.65))
                        } else {
                            Stroke::NONE
                        };
                        let txt_col = if active { Color32::WHITE } else { TEXT_MUTED };
                        let btn = egui::Button::new(egui::RichText::new(label).size(12.0).color(txt_col))
                            .fill(fill)
                            .stroke(stroke)
                            .corner_radius(CornerRadius::same(7))
                            .min_size(Vec2::new(0.0, 24.0));
                        if ui.add(btn).on_hover_cursor(egui::CursorIcon::PointingHand).clicked() && !active {
                            *current = val;
                            changed = true;
                        }
                    }
                });
            });
    });
    changed
}

pub fn primary_button(
    ui: &mut egui::Ui,
    label: &str,
    accent: Color32,
    icon: Option<NavIcon>,
    min_size: Vec2,
) -> Response {
    let ink = if accent == RAY_CYAN || accent == STATUS_GREEN {
        INK_ON_CYAN
    } else {
        Color32::WHITE
    };
    let font = FontId::new(13.0, FontFamily::Proportional);
    let galley = ui.painter().layout_no_wrap(label.to_string(), font, ink);
    let icon_pad = if icon.is_some() { 18.0 } else { 0.0 };
    let w = (galley.size().x + icon_pad + 26.0).max(min_size.x);
    let h = (galley.size().y + 14.0).max(min_size.y).max(32.0);
    let (rect, resp) = ui.allocate_exact_size(Vec2::new(w, h), Sense::click());
    if ui.is_rect_visible(rect) {
        let fill = if resp.is_pointer_button_down_on() {
            accent.gamma_multiply(0.86)
        } else if resp.hovered() {
            Color32::from_rgb(
                accent.r().saturating_add(18),
                accent.g().saturating_add(18),
                accent.b().saturating_add(18),
            )
        } else {
            accent
        };
        ui.painter().rect_filled(rect, CornerRadius::same(9), fill);
        let content_w = galley.size().x + icon_pad;
        let start_x = rect.center().x - content_w * 0.5;
        if let Some(ic) = icon {
            let ir = Rect::from_center_size(Pos2::new(start_x + 6.0, rect.center().y), Vec2::splat(13.0));
            paint_icon(ui.painter(), ir, ic, ink);
        }
        ui.painter().galley(
            Pos2::new(start_x + icon_pad, rect.center().y - galley.size().y * 0.5),
            galley,
            ink,
        );
    }
    resp.on_hover_cursor(egui::CursorIcon::PointingHand)
}

pub fn secondary_button(ui: &mut egui::Ui, label: &str) -> Response {
    let btn = egui::Button::new(egui::RichText::new(label).size(12.5).color(TEXT_PRIMARY))
        .fill(BG_ELEVATED)
        .stroke(Stroke::new(1.0_f32, BORDER_STRONG))
        .corner_radius(CornerRadius::same(8))
        .min_size(Vec2::new(0.0, 30.0));
    ui.add(btn).on_hover_cursor(egui::CursorIcon::PointingHand)
}

pub fn status_pill(ui: &mut egui::Ui, text: &str, accent: Color32, dot: bool) {
    egui::Frame::NONE
        .fill(accent.gamma_multiply(0.15))
        .corner_radius(CornerRadius::same(11))
        .stroke(Stroke::new(1.0_f32, accent.gamma_multiply(0.42)))
        .inner_margin(Margin::symmetric(9, 3))
        .show(ui, |ui| {
            ui.horizontal(|ui| {
                ui.spacing_mut().item_spacing.x = 5.0;
                if dot {
                    let (r, _) = ui.allocate_exact_size(Vec2::splat(7.0), Sense::hover());
                    ui.painter().circle_filled(r.center(), 3.2, accent);
                }
                ui.label(egui::RichText::new(text).size(11.5).strong().color(accent));
            });
        });
}

/// Cyan-to-coral gradient progress capsule matching `NX18Bar` in Mac Beam.
pub fn gradient_progress_bar(ui: &mut egui::Ui, frac: Option<f32>, width: f32, height: f32) {
    let (rect, _) = ui.allocate_exact_size(Vec2::new(width, height), Sense::hover());
    if !ui.is_rect_visible(rect) {
        return;
    }
    let p = ui.painter();
    let rad = height * 0.5;
    p.rect_filled(rect, rad, Color32::from_rgba_unmultiplied(255, 255, 255, 28));

    let (x0, x1) = if let Some(f) = frac {
        let clamped = f.clamp(0.0, 1.0);
        (rect.left(), rect.left() + (rect.width() * clamped).max(height))
    } else {
        let t = (ui.ctx().input(|i| i.time) * 0.9).sin() as f32 * 0.5 + 0.5;
        let band = rect.width() * 0.30;
        let sx = rect.left() + (rect.width() - band) * t;
        ui.ctx().request_repaint();
        (sx, sx + band)
    };

    let fill_w = (x1 - x0).max(0.0);
    if fill_w > 1.0 {
        let steps = 16usize;
        let seg_w = fill_w / steps as f32;
        for i in 0..steps {
            let t = i as f32 / (steps - 1) as f32;
            let col = Color32::from_rgb(
                (RAY_CYAN.r() as f32 * (1.0 - t) + RAY_CORAL.r() as f32 * t) as u8,
                (RAY_CYAN.g() as f32 * (1.0 - t) + RAY_CORAL.g() as f32 * t) as u8,
                (RAY_CYAN.b() as f32 * (1.0 - t) + RAY_CORAL.b() as f32 * t) as u8,
            );
            let seg = Rect::from_min_max(
                Pos2::new(x0 + seg_w * i as f32, rect.top()),
                Pos2::new((x0 + seg_w * (i + 1) as f32 + 0.5).min(x1), rect.bottom()),
            );
            let r = if i == 0 || i + 1 == steps { rad } else { 0.0 };
            p.rect_filled(seg, r, col);
        }
    }
}

/// Paints a smooth, multi-stop ambient twilight gradient with soft cyan/coral/indigo aurora
/// washes across the full viewport (`NX18Glow`-style, zero banding).
pub fn paint_ambient_backdrop(painter: &egui::Painter, rect: Rect) {
    if rect.width() <= 1.0 || rect.height() <= 1.0 {
        return;
    }
    const COLS: usize = 16;
    const ROWS: usize = 10;
    let mut mesh = egui::Mesh::default();
    mesh.vertices.reserve((COLS + 1) * (ROWS + 1));
    mesh.indices.reserve(COLS * ROWS * 6);

    for row in 0..=ROWS {
        let v = row as f32 / ROWS as f32;
        let y = rect.top() + v * rect.height();
        for col in 0..=COLS {
            let u = col as f32 / COLS as f32;
            let x = rect.left() + u * rect.width();

            // Diagonal deep twilight base: midnight navy -> slate indigo -> obsidian plum
            let diag = (u * 0.55 + v * 0.45).clamp(0.0, 1.0);
            let mut r = 11.0 + diag * 9.0;
            let mut g = 16.0 + (1.0 - (diag - 0.5).abs() * 2.0) * 6.0;
            let mut b = 28.0 + (1.0 - (diag - 0.45).abs() * 1.8).max(0.0) * 9.0;

            // Soft Gaussian aurora 1: top-left cyan wash
            let d1 = ((u - 0.14).powi(2) + (v - 0.10).powi(2)) / (2.0 * 0.48_f32.powi(2));
            let g1 = (-d1).exp();
            g += g1 * 34.0;
            b += g1 * 48.0;

            // Soft Gaussian aurora 2: top-right coral-rose wash
            let d2 = ((u - 0.88).powi(2) + (v - 0.14).powi(2)) / (2.0 * 0.44_f32.powi(2));
            let g2 = (-d2).exp();
            r += g2 * 38.0;
            g += g2 * 12.0;
            b += g2 * 20.0;

            // Soft Gaussian aurora 3: lower-center indigo lift
            let d3 = ((u - 0.52).powi(2) + (v - 0.94).powi(2)) / (2.0 * 0.52_f32.powi(2));
            let g3 = (-d3).exp();
            r += g3 * 12.0;
            g += g3 * 22.0;
            b += g3 * 46.0;

            let color = Color32::from_rgb(
                r.clamp(0.0, 255.0) as u8,
                g.clamp(0.0, 255.0) as u8,
                b.clamp(0.0, 255.0) as u8,
            );
            mesh.vertices.push(egui::epaint::Vertex {
                pos: Pos2::new(x, y),
                uv: egui::epaint::WHITE_UV,
                color,
            });
        }
    }

    let stride = (COLS + 1) as u32;
    for row in 0..ROWS as u32 {
        for col in 0..COLS as u32 {
            let i0 = row * stride + col;
            let i1 = i0 + 1;
            let i2 = i0 + stride;
            let i3 = i2 + 1;
            mesh.indices.extend_from_slice(&[i0, i1, i3, i0, i3, i2]);
        }
    }
    painter.add(egui::Shape::mesh(mesh));
}

pub fn format_bytes(bytes: u64) -> String {
    const KIB: f64 = 1024.0;
    const MIB: f64 = 1024.0 * 1024.0;
    const GIB: f64 = 1024.0 * 1024.0 * 1024.0;
    let b = bytes as f64;
    if b >= GIB {
        format!("{:.2} GiB", b / GIB)
    } else if b >= MIB {
        format!("{:.1} MiB", b / MIB)
    } else if b >= KIB {
        format!("{:.1} KiB", b / KIB)
    } else {
        format!("{bytes} B")
    }
}
