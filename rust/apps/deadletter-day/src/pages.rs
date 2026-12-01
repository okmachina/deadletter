//! The pages: sign-in, the mailbox/message list, the message detail,
//! and compose.

use crate::model::Scene;
use crate::res;
use chrono::{DateTime, Utc};
use day::prelude::*;
use deadletter_client::{EmailDetail, EmailSummary};

/// The sign-in form: server, address, password, and the status line.
pub(crate) fn sign_in_page() -> impl Piece {
    let scene = Scene::ambient();
    scroll(
        column((
            label(res::str::sign_in_title())
                .font(Font::LargeTitle)
                .a11y(|a| a.role(Role::Heading(1)))
                .id(day::id!(sign_in_title)),
            form((section((
                labeled(
                    res::str::field_server(),
                    text_field(scene.server)
                        .placeholder(res::str::field_server_hint())
                        .id(day::id!(field_server)),
                ),
                labeled(
                    res::str::field_address(),
                    text_field(scene.address)
                        .placeholder(res::str::field_address_hint())
                        .id(day::id!(field_address)),
                ),
                labeled(
                    res::str::field_password(),
                    secure_field(scene.password).id(day::id!(field_password)),
                ),
            )),)),
            button(res::str::cmd_sign_in())
                .action(move || scene.sign_in())
                .id(day::id!(sign_in_button)),
            when(
                move || scene.signing_in.get(),
                || spinner().id(day::id!(signing_in_spinner)),
            ),
            label(move || scene.status.get()).id(day::id!(sign_in_status)),
        ))
        .spacing(Space::M)
        .padding(Space::L),
    )
}

/// The mail section: mailbox buttons, search, the message list, and the
/// detail pushed on top when a message opens.
pub(crate) fn mail_page() -> impl Piece {
    let scene = Scene::ambient();
    nav_stack(scene.path, mail_list(scene))
        .destination(move |id| message_detail(scene, id.clone()))
        .id(day::id!(mail_stack))
}

/// The message list for the selected mailbox.
fn mail_list(scene: Scene) -> impl Piece {
    column((
        row((each(
            items(move || scene.mailboxes.get(), |m| m.id.clone()),
            move |slot| {
                button(move || slot.field(|m| m.name.clone()))
                    .action(move || scene.select_mailbox(slot.key()))
                    .id_of(move || id!(mailbox_button, slot.key()))
            },
        ),))
        .spacing(Space::S)
        .id(day::id!(mailbox_row)),
        search_field(scene.query)
            .placeholder(res::str::field_search())
            .id(day::id!(search_field)),
        list(
            items(move || scene.visible_emails(), |e| e.id.clone()),
            move |slot| {
                list_item(move || slot.field(subject))
                    .subtitle(move || slot.field(sender))
                    .detail(move || slot.field(|e| format_date(e.received_at)))
                    .id_of(move || id!(message_row, slot.key()))
            },
        )
        .on_select(move |id: String| scene.open_email(id))
        .empty(move || {
            label(move || {
                if scene.query.get().is_empty() {
                    res::str::mail_empty().format()
                } else {
                    res::str::mail_empty_search().format()
                }
            })
            .secondary()
            .padding(Space::L)
            .id(day::id!(mail_empty))
        })
        .id(day::id!(message_list))
        .grow(Dimension::Both),
        label(move || scene.status.get()).id(day::id!(mail_status)),
    ))
    .spacing(Space::S)
    .padding(Space::M)
}

/// The detail for one message: headers, body, and the actions.
fn message_detail(scene: Scene, id: String) -> impl Piece {
    column((
        when(
            move || scene.detail_loading.get(),
            || {
                label(res::str::detail_loading())
                    .secondary()
                    .id(day::id!(detail_loading))
            },
        ),
        when(
            move || scene.detail.get().is_none() && !scene.detail_loading.get(),
            || {
                label(res::str::detail_no_selection())
                    .secondary()
                    .id(day::id!(detail_none))
            },
        ),
        keyed(
            move || scene.detail.get().map(|d| d.id().to_string()),
            move |_| {
                // A fresh owned copy per build: the builder is `Fn`, so the
                // action below cannot move the captured `id` out of it.
                let id = id.clone();
                let Some(detail) = scene.detail.get() else {
                    return column(()).any();
                };
                scroll(
                    column((
                        label(subject(&detail.summary))
                            .font(Font::Title2)
                            .id(day::id!(detail_subject)),
                        label(sender(&detail.summary))
                            .font(Font::Headline)
                            .id(day::id!(detail_sender)),
                        label(detail_text(&detail)).id(day::id!(detail_body)),
                        row((
                            button(res::str::cmd_reply())
                                .action(move || scene.reply())
                                .id(day::id!(detail_reply)),
                            button(res::str::cmd_delete())
                                .action(move || scene.delete_email(id.clone()))
                                .id(day::id!(detail_delete)),
                        ))
                        .spacing(Space::S),
                    ))
                    .spacing(Space::S)
                    .padding(Space::L),
                )
                .any()
            },
        ),
    ))
    .grow(Dimension::Both)
}

/// The compose form: to, subject, body, and Send.
pub(crate) fn compose_page() -> impl Piece {
    let scene = Scene::ambient();
    scroll(
        column((
            form((section((
                labeled(
                    res::str::compose_to(),
                    text_field(scene.compose_to)
                        .placeholder(res::str::compose_to_hint())
                        .id(day::id!(compose_to)),
                ),
                labeled(
                    res::str::compose_subject(),
                    text_field(scene.compose_subject)
                        .placeholder(res::str::compose_subject_hint())
                        .id(day::id!(compose_subject)),
                ),
                labeled(
                    res::str::compose_body(),
                    text_area(scene.compose_body).id(day::id!(compose_body)),
                ),
            )),)),
            button(res::str::cmd_send())
                .action(move || scene.send_message())
                .id(day::id!(compose_send)),
            when(
                move || scene.sending.get(),
                || spinner().id(day::id!(sending_spinner)),
            ),
            label(move || scene.status.get()).id(day::id!(compose_status)),
        ))
        .spacing(Space::M)
        .padding(Space::L),
    )
}

/// A message's subject, or the localized placeholder when it has none.
fn subject(email: &EmailSummary) -> String {
    match email.subject.as_deref() {
        Some(subject) if !subject.is_empty() => subject.to_string(),
        _ => res::str::no_subject().format(),
    }
}

/// The first sender's display name.
fn sender(email: &EmailSummary) -> String {
    email
        .from
        .first()
        .map(|a| a.display_name().to_string())
        .unwrap_or_default()
}

/// A received time as a short day + month, e.g. `1 Dec`.
fn format_date(unix: i64) -> String {
    DateTime::<Utc>::from_timestamp(unix, 0)
        .map(|d| d.format("%e %b").to_string())
        .unwrap_or_default()
}

/// The detail's plain-text body.
fn detail_text(detail: &EmailDetail) -> String {
    detail.text_body.clone()
}
