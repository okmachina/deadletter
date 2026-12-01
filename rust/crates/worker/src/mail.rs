//! MIME parsing and building for the worker, via the adopted Stalwart
//! crates. This is the Rust replacement for Swift `MailCore`: inbound
//! mail is parsed with `mail-parser`, outbound mail is built with
//! `mail-builder`.

/// What the worker needs from an inbound message.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ParsedMail {
    pub subject: Option<String>,
    pub from: Option<String>,
    pub text: Option<String>,
}

/// Parses a raw RFC 5322 message. Returns `None` when it is not a
/// message at all.
pub fn parse_inbound(raw: &[u8]) -> Option<ParsedMail> {
    let message = mail_parser::MessageParser::default().parse(raw)?;
    let from = message
        .from()
        .and_then(|list| list.first())
        .and_then(|mailbox| mailbox.address())
        .map(str::to_string);
    Some(ParsedMail {
        subject: message.subject().map(str::to_string),
        from,
        text: message.body_text(0).map(|cow| cow.into_owned()),
    })
}

/// Builds a plain-text RFC 5322 message, as the Swift worker does when
/// it files a sent draft and hands it to the `send_email` binding.
pub fn build_message(from: &str, to: &str, subject: &str, text: &str) -> std::io::Result<Vec<u8>> {
    mail_builder::MessageBuilder::new()
        .from(from)
        .to(to)
        .subject(subject)
        .text_body(text)
        .write_to_vec()
}

#[cfg(test)]
mod tests {
    use super::*;

    const RAW: &[u8] = b"From: Alice <alice@example.org>\r\n\
        To: Jane <jane@example.com>\r\n\
        Subject: Hello\r\n\
        Content-Type: text/plain; charset=utf-8\r\n\r\n\
        Hello, Jane.\r\n";

    #[test]
    fn parses_a_message() {
        let parsed = parse_inbound(RAW).expect("parse");
        assert_eq!(parsed.subject.as_deref(), Some("Hello"));
        assert_eq!(parsed.from.as_deref(), Some("alice@example.org"));
        assert_eq!(parsed.text.as_deref(), Some("Hello, Jane.\r\n"));
    }

    #[test]
    fn builds_a_message_and_it_parses_back() {
        let built = build_message("jane@example.com", "alice@example.org", "Re: Hello", "Hi.")
            .expect("build");
        let parsed = parse_inbound(&built).expect("re-parse");
        assert_eq!(parsed.subject.as_deref(), Some("Re: Hello"));
        assert_eq!(parsed.text.as_deref(), Some("Hi."));
    }

    #[test]
    fn headerless_input_parses_but_has_no_headers() {
        // mail-parser is lenient: header-less input still yields a message,
        // just one with no headers and no body text.
        let parsed = parse_inbound(b"this is not a message\r\n\r\n").expect("parse");
        assert_eq!(parsed.subject, None);
        assert_eq!(parsed.from, None);
        // The trailing blank line becomes an empty text body.
        assert!(parsed.text.as_deref().unwrap_or("").is_empty());
    }
}
