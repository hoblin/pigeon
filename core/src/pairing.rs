use std::net::SocketAddrV4;

use anyhow::Result;
use qrcode::QrCode;
use qrcode::render::unicode::Dense1x2;
use url::Url;

pub fn link(name: &str, address: SocketAddrV4) -> Url {
    Url::parse_with_params(
        "pigeon://pair",
        [("address", address.to_string()), ("name", name.into())],
    )
    .expect("a pairing link is a valid URL")
}

pub fn code(link: &Url) -> Result<String> {
    // Inverted for a dark terminal: its background has to show as the code's light modules.
    let qr = QrCode::new(link.as_str())?
        .render::<Dense1x2>()
        .dark_color(Dense1x2::Light)
        .light_color(Dense1x2::Dark)
        .build();
    Ok(format!(
        "{qr}\n\nPoint the iPhone's Camera at the code and tap \"Open in Pigeon\".\n{link}\n"
    ))
}

#[cfg(test)]
mod tests {
    use std::net::Ipv4Addr;

    use super::*;

    #[test]
    fn links_the_phone_to_this_computer_by_its_name_and_address() {
        let link = link(
            "desktop",
            SocketAddrV4::new(Ipv4Addr::new(100, 101, 102, 103), 8780),
        );

        assert_eq!(
            link.as_str(),
            "pigeon://pair?address=100.101.102.103%3A8780&name=desktop"
        );
    }

    #[test]
    fn form_encodes_a_name_with_spaces_and_symbols() {
        let link = link(
            "ada's mac & pc",
            SocketAddrV4::new(Ipv4Addr::LOCALHOST, 8780),
        );

        assert_eq!(
            link.as_str(),
            "pigeon://pair?address=127.0.0.1%3A8780&name=ada%27s+mac+%26+pc"
        );
    }

    #[test]
    fn follows_the_code_with_the_link_itself() {
        let link = link("desktop", SocketAddrV4::new(Ipv4Addr::LOCALHOST, 8780));

        let code = code(&link).unwrap();

        assert!(code.ends_with(&format!("{link}\n")));
    }
}
