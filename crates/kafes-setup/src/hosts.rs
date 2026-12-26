//! Keeps the name `localhost` on this PC.
//!
//! Tailcat 0.6.0 passes every connection to `localhost`. It looks for that name in the hosts file,
//! where Windows leaves it out, and then asks the DNS server. Whoever answers there would get the
//! connection, and with it the password of the user.

use std::net::IpAddr;

/// What Kafes Helper adds to the hosts file, and takes out again.
const LINE: &str = "127.0.0.1 localhost # Kafes Helper";

/// Whether the file has an address for `localhost`, and none that is not this PC. This reads it like
/// Go, and so Tailcat: a name with a dot at its end, or behind another kind of space, is another one.
pub fn names_this_pc(file: &[u8]) -> bool {
    let mut found = false;
    for line in String::from_utf8_lossy(file).lines() {
        let entry = line.split('#').next().unwrap_or_default();
        let mut fields = entry
            .split([' ', '\t', '\r'])
            .filter(|field| !field.is_empty());
        let address = fields.next().unwrap_or_default();
        if !fields.any(|name| name.eq_ignore_ascii_case("localhost")) {
            continue;
        }
        if !address
            .parse()
            .is_ok_and(|address: IpAddr| address.is_loopback())
        {
            return false;
        }
        found = true;
    }
    found
}

/// What to put at the end of the file.
pub fn addition(file: &[u8]) -> String {
    let first = if file.last().is_none_or(|last| *last == b'\n') {
        ""
    } else {
        "\r\n"
    };
    format!("{first}{LINE}\r\n")
}

/// The file without the line of Kafes Helper.
pub fn removal(file: &[u8]) -> Vec<u8> {
    file.split_inclusive(|byte| *byte == b'\n')
        .filter(|line| line.trim_ascii() != LINE.as_bytes())
        .flatten()
        .copied()
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The end of the file that comes with Windows.
    const WINDOWS: &str = "# localhost name resolution is handled within DNS itself.\r\n\
                           #\t127.0.0.1       localhost\r\n#\t::1             localhost\r\n";

    #[test]
    fn localhost_is_only_this_pc() {
        for (file, is_this_pc) in [
            ("", false),
            (WINDOWS, false),
            ("127.0.0.1 localhost", true),
            ("::1\tpc LocalHost # mine\r\n10.0.0.1 server\r\n", true),
            ("127.0.0.1 localhost.", false),
            ("127.0.0.1\u{a0}localhost", false),
            ("127.0.0.1 localhosts\n10.0.0.1 my.localhost\n", false),
            ("127.0.0.1 localhost\n10.0.0.1 localhost\n", false),
            ("fe80::1%3 localhost\n127.0.0.1 localhost\n", false),
        ] {
            assert_eq!(names_this_pc(file.as_bytes()), is_this_pc, "{file}");
        }
    }

    #[test]
    fn the_line_comes_and_goes_alone() {
        // Not everything in the file has to be UTF-8.
        for before in ["", WINDOWS, "10.0.0.1 server"]
            .map(|text| text.as_bytes().to_vec())
            .into_iter()
            .chain([b"# Caf\xe9\r\n".to_vec()])
        {
            let mut file = before.clone();
            file.extend(addition(&before).into_bytes());
            assert!(names_this_pc(&file));
            file.extend(b"10.0.0.2 later\n");
            let after = removal(&file);
            assert!(!names_this_pc(&after));
            assert!(after.starts_with(&before));
            assert!(after.ends_with(b"10.0.0.2 later\n"));
        }
    }
}
