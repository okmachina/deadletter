//! Deadletter: a JMAP mail client on Day, backed by `deadletter-client`
//! (jmap-client 0.4.5 + a thin deadletter layer). Sign-in, mailbox list,
//! message list with search, message view, and compose — mirroring the
//! Skip app's screens, with live updates via Email/queryChanges polling
//! built in from the start.

use day::prelude::*;

mod model;
mod pages;

use model::Scene;

// Typed constants for everything under resource/.
day::resources!();
// The mobile and web entry point; desktop enters through src/main.rs.
day::day_start!(options: res::window_options(), root);

day::routes! {
    /// The app's sections, which are also the routes links and dayscript navigate to.
    pub(crate) enum Section {
        Mail => "mail",
        Compose => "compose",
    }
}

/// The window's content: sign-in until signed in, then the mail and
/// compose sections.
pub fn root() -> impl Piece {
    Scene::scoped(move |scene| {
        app_menu(menus(scene));
        // Reload the list whenever the search text changes. (No debounce
        // yet: every keystroke queries the server. The last response wins
        // only by arrival order — a known race for milestone 2.)
        day::reactive::Effect::new(move || {
            let _ = scene.query.get();
            if scene.signed_in.get() {
                scene.load_emails();
            }
        });
        column((
            when(move || !scene.signed_in.get(), pages::sign_in_page),
            when(move || scene.signed_in.get(), move || main_ui(scene)),
        ))
        .grow(Dimension::Both)
    })
}

/// The signed-in UI: Mail and Compose sections.
fn main_ui(scene: Scene) -> impl Piece {
    nav(scene.section)
        .title(res::str::app_title())
        .items((
            item(Section::Mail, res::str::nav_mail()).page(pages::mail_page),
            item(Section::Compose, res::str::nav_compose()).page(pages::compose_page),
        ))
        .restore("app.section")
        .id(day::id!(nav))
}

/// The menu bar; menu roles supply the native editing commands.
fn menus(scene: Scene) -> Vec<MenuEntry> {
    vec![
        sub_menu(
            res::str::menu_file(),
            vec![
                menu_item(res::str::cmd_new_message())
                    .shortcut(Shortcut::primary("n"))
                    .action(move || scene.section.set(Section::Compose)),
                menu_item(res::str::cmd_refresh())
                    .shortcut(Shortcut::primary("r"))
                    .action(move || scene.load_emails()),
                menu_role(MenuRole::CloseWindow),
            ],
        ),
        sub_menu(
            res::str::menu_edit(),
            vec![
                menu_role(MenuRole::Undo),
                menu_role(MenuRole::Redo),
                menu_separator(),
                menu_role(MenuRole::Cut),
                menu_role(MenuRole::Copy),
                menu_role(MenuRole::Paste),
                menu_role(MenuRole::SelectAll),
            ],
        ),
    ]
}
