//! Builds from links (issue #53): a link to one of the build sites PoB's Import tab knows, or a page that links to
//! one, pasted where a build code goes.
//!
//! Which sites those are, and where a link's code downloads from, is PoB's own list, asked of engine 0 (`links.match`,
//! `src/Ext/Engine/Links.lua`), so a site upstream adds works after the nightly merge. This file decides whether the
//! pasted text is a link at all, turns away the pages that hold no build, downloads, and says in plain words what went
//! wrong. Nothing goes on the network until the user imports.
//!
//! The network is passed in (`fetch`), so all of this is tested without it.

use crate::builds;
use crate::session::Shared;
use pob_engine::{Error, Result};
use reqwest::Url;
use serde::Deserialize;
use serde_json::json;
use std::collections::HashSet;
use std::io::Read;
use std::time::Duration;

/// Sent with every download: the program's name and nothing about the user.
const USER_AGENT: &str = "Path of Slop";
/// No build code or build page comes near this.
const MAX_BYTES: u64 = 16 * 1024 * 1024;
/// The most addresses of one page asked about at once.
const MAX_CANDIDATES: usize = 5000;
/// A build code on a page is at least this long; shorter runs aren't tried.
const MIN_CODE_LENGTH: usize = 100;

/// What a download gave.
#[derive(Debug, Clone)]
pub struct Fetched {
    pub status: u16,
    /// Cloudflare's "Just a moment…" check answered instead of the site: only browsers get past it.
    pub challenge: bool,
    pub body: String,
}

/// A link PoB's Import tab knows, from `links.match`.
#[derive(Debug, Clone, Deserialize)]
pub struct Match {
    /// Its place in the list asked about.
    #[allow(dead_code)]
    pub index: usize,
    pub link: String,
    pub site: String,
    /// Where its code downloads from.
    pub url: String,
}

/// The build's XML when `pasted` is a link, downloaded from the site; None when it isn't a link and is read as a code.
pub fn build_behind(shared: &Shared, pasted: &str) -> Result<Option<String>> {
    if !looks_like_link(pasted.trim()) {
        return Ok(None);
    }
    let client = reqwest::blocking::Client::builder()
        .user_agent(USER_AGENT)
        .connect_timeout(Duration::from_secs(10))
        .timeout(Duration::from_secs(30))
        .build()
        .map_err(|error| Error::new(format!("couldn't get ready to download: {error}")))?;
    resolve(pasted, &mut |links| match_links(shared, links), &mut |url| download(&client, url))
}

/// Asks engine 0 which of `links` PoB's Import tab knows.
fn match_links(shared: &Shared, links: &[String]) -> Result<Vec<Match>> {
    if links.is_empty() {
        return Ok(Vec::new());
    }
    let answer = shared.ask_engine(&json!({ "cmd": "links.match", "links": links }))?;
    serde_json::from_value(answer["matches"].clone()).map_err(|error| Error::new(format!("the engine's answer about links has an unexpected shape: {error}")))
}

/// Downloads `url`, at most [`MAX_BYTES`] of it.
fn download(client: &reqwest::blocking::Client, url: &str) -> Result<Fetched> {
    let host = host_of(url);
    let response = client.get(url).send().map_err(|error| {
        if error.is_timeout() {
            Error::new(format!("{host} took too long to answer: try again later"))
        } else if error.is_connect() {
            Error::new(format!("couldn't reach {host}: check the internet connection"))
        } else {
            Error::new(format!("couldn't download from {host}: {error}"))
        }
    })?;
    let status = response.status().as_u16();
    let challenge = response.headers().get("cf-mitigated").is_some_and(|value| value.as_bytes().eq_ignore_ascii_case(b"challenge"));
    let mut bytes = Vec::new();
    response
        .take(MAX_BYTES + 1)
        .read_to_end(&mut bytes)
        .map_err(|error| Error::new(if error.to_string().contains("timed out") { format!("{host} took too long to answer: try again later") } else { format!("the download from {host} broke off: {error}") }))?;
    if bytes.len() as u64 > MAX_BYTES {
        return Err(Error::new(format!("{host} sent more than 16 MB: that isn't a build")));
    }
    Ok(Fetched { status, challenge, body: String::from_utf8_lossy(&bytes).into_owned() })
}

/// The steps from what was pasted to a build, with the engine and the network passed in. None: not a link.
fn resolve(pasted: &str, matcher: &mut dyn FnMut(&[String]) -> Result<Vec<Match>>, fetch: &mut dyn FnMut(&str) -> Result<Fetched>) -> Result<Option<String>> {
    let text = pasted.trim();
    if !looks_like_link(text) {
        return Ok(None);
    }
    let address = parse_link(text)?;
    if let Some(refusal) = refusal(&address) {
        return Err(Error::new(refusal));
    }
    // A link PoB's Import tab knows: its code downloads from the address PoB's list gives. PoB's patterns ask for
    // https://, which a link copied without it, or with http://, gets
    let lower = text.to_ascii_lowercase();
    let link = if lower.starts_with("https://") {
        text.to_string()
    } else if lower.starts_with("http://") {
        format!("https://{}", &text["http://".len()..])
    } else {
        format!("https://{text}")
    };
    if let Some(found) = matcher(&[link])?.into_iter().next() {
        return build_from(&found, fetch).map(Some);
    }

    // Some other page, such as a build guide: the one build it links to, or the one build code it shows
    let host = host_of(address.as_str());
    let page = accepted(fetch(address.as_str())?, &host, false)?;
    let candidates = addresses_on(&page, &address);
    let mut seen = HashSet::new();
    let found: Vec<Match> = matcher(&candidates)?.into_iter().filter(|found| seen.insert(found.url.clone())).collect();
    match found.as_slice() {
        [one] => return build_from(one, fetch).map(Some),
        [] => {}
        several => {
            let shown: Vec<&str> = several.iter().take(3).map(|found| found.link.as_str()).collect();
            let more = if several.len() > 3 { ", …" } else { "" };
            return Err(Error::new(format!(
                "that page links to {} builds: paste the link of the one you want ({}{more})",
                several.len(),
                shown.join(", ")
            )));
        }
    }
    let mut codes = codes_on(&page);
    match codes.len() {
        1 => Ok(codes.pop()),
        0 => Err(Error::new(
            "there is no Path of Building build on that page, nor a link to one that Path of Slop knows. Paste the build's code, or a link from a site PoB imports from (pobb.in, pob.codes, poe.ninja, Maxroll's Path of Building links and the others in PoB's Import tab)",
        )),
        count => Err(Error::new(format!("that page shows {count} build codes: copy the one you want and paste it"))),
    }
}

/// The build at a link PoB's list knows.
fn build_from(found: &Match, fetch: &mut dyn FnMut(&str) -> Result<Fetched>) -> Result<String> {
    let body = accepted(fetch(&found.url)?, &found.site, true)?;
    builds::decode_code(&body).map_err(|_| Error::new(format!("{} answered, but not with a Path of Building build", found.site)))
}

/// The body of a download that worked, or why it didn't in plain words. `build`: the address is a build's, not a page's.
fn accepted(fetched: Fetched, site: &str, build: bool) -> Result<String> {
    let Fetched { status, challenge, body } = fetched;
    let checked_by_cloudflare = challenge || (matches!(status, 403 | 503) && (body.contains("Just a moment") || body.contains("challenge-platform")));
    if checked_by_cloudflare {
        return Err(Error::new(format!("{site} lets only browsers in, so Path of Slop can't read it: open the link in a browser and copy the build code it shows")));
    }
    match status {
        200..=299 => Ok(body),
        400 | 404 | 410 => Err(Error::new(if build {
            format!("there is no build at that link ({site} says it has none)")
        } else {
            format!("{site} says that page doesn't exist")
        })),
        401 | 403 => Err(Error::new(format!("{site} won't show that to Path of Slop (error {status})"))),
        429 => Err(Error::new(format!("{site} is turning requests away for now: try again in a minute"))),
        500..=599 => Err(Error::new(format!("{site} had a problem (error {status}): try again later"))),
        _ => Err(Error::new(format!("{site} answered with error {status}"))),
    }
}

/// The pages that hold no Path of Building build, with what to paste instead. None: worth a try.
fn refusal(address: &Url) -> Option<String> {
    let host = address.host_str().unwrap_or_default().to_ascii_lowercase();
    let on = |site: &str| host == site || host.ends_with(&format!(".{site}"));
    if on("mobalytics.gg") {
        return Some(
            "Path of Slop can't read Mobalytics pages: the site lets only browsers in, and its builds have no Path of Building code. If the build's description has a Path of Building link (pobb.in, pob.codes and the like), paste that instead"
                .to_string(),
        );
    }
    if on("maxroll.gg") && address.path().starts_with("/poe2/planner/") {
        return Some(
            "Maxroll's planner pages have no Path of Building code, only Maxroll's own planner. If the build guide has a \"Path of Building\" button, paste the link behind it instead"
                .to_string(),
        );
    }
    None
}

/// A link rather than a code or XML: one word that starts with http:// or https://, or with a host name and a path
/// (`pobb.in/…`). A build code never has a dot in it.
fn looks_like_link(text: &str) -> bool {
    if text.is_empty() || text.contains(char::is_whitespace) {
        return false;
    }
    let lower = text.to_ascii_lowercase();
    if lower.starts_with("http://") || lower.starts_with("https://") {
        return true;
    }
    let Some((host, _)) = text.split_once('/') else { return false };
    let labels: Vec<&str> = host.split('.').collect();
    labels.len() >= 2
        && labels.iter().all(|label| !label.is_empty() && label.chars().all(|c| c.is_ascii_alphanumeric() || c == '-'))
        && labels.last().is_some_and(|tld| tld.len() >= 2 && tld.chars().all(|c| c.is_ascii_alphabetic()))
}

/// The pasted link as an address, https when it has no scheme.
fn parse_link(text: &str) -> Result<Url> {
    let lower = text.to_ascii_lowercase();
    let full = if lower.starts_with("http://") || lower.starts_with("https://") { text.to_string() } else { format!("https://{text}") };
    Url::parse(&full).map_err(|_| Error::new("that link isn't a whole address: copy it again from the browser's address bar"))
}

/// The host of an address, for messages.
fn host_of(url: &str) -> String {
    Url::parse(url).ok().and_then(|url| url.host_str().map(|host| host.trim_start_matches("www.").to_string())).unwrap_or_else(|| "the site".to_string())
}

/// The addresses on a page, in order, each once: its links (`href`, relative ones made whole) and the addresses
/// written out in its text and scripts.
fn addresses_on(page: &str, base: &Url) -> Vec<String> {
    let mut seen = HashSet::new();
    let mut found = Vec::new();
    let mut keep = |address: String| {
        if (address.starts_with("http://") || address.starts_with("https://")) && found.len() < MAX_CANDIDATES && seen.insert(address.clone()) {
            found.push(address);
        }
    };
    for value in href_values(page) {
        let value = value.replace("&amp;", "&");
        if let Ok(address) = base.join(value.trim()) {
            keep(address.to_string());
        }
    }
    // Scripts write `/` as `\/` in their JSON
    let text = page.replace("\\/", "/");
    for scheme in ["https://", "http://"] {
        let mut rest = text.as_str();
        while let Some(at) = rest.find(scheme) {
            let tail = &rest[at..];
            let end = tail.find(|c: char| c.is_whitespace() || matches!(c, '"' | '\'' | '<' | '>' | '`' | '\\' | ')' | ']')).unwrap_or(tail.len());
            keep(tail[..end].replace("&amp;", "&").trim_end_matches(['.', ',', ';']).to_string());
            rest = &tail[scheme.len()..];
        }
    }
    found
}

/// The values of the page's `href` attributes.
fn href_values(page: &str) -> Vec<&str> {
    let mut values = Vec::new();
    let lower = page.to_ascii_lowercase();
    let mut from = 0;
    while let Some(at) = lower[from..].find("href=") {
        let start = from + at + "href=".len();
        from = start;
        let Some(quote) = page[start..].chars().next().filter(|c| *c == '"' || *c == '\'') else { continue };
        let inner = start + 1;
        if let Some(length) = page[inner..].find(quote) {
            values.push(&page[inner..inner + length]);
            from = inner + length;
        }
    }
    values
}

/// The Path of Building builds whose codes the page shows, each once, as XML. A code is URL-safe base64 of zlib data,
/// so it starts with "eN" or "eJ".
fn codes_on(page: &str) -> Vec<String> {
    let is_code_char = |c: char| c.is_ascii_alphanumeric() || matches!(c, '-' | '_' | '+' | '/' | '=');
    let mut seen = HashSet::new();
    let mut builds = Vec::new();
    for run in page.split(|c: char| !is_code_char(c)) {
        if run.len() >= MIN_CODE_LENGTH && (run.starts_with("eN") || run.starts_with("eJ")) && seen.insert(run) {
            if let Ok(xml) = builds::decode_code(run) {
                if !builds.contains(&xml) {
                    builds.push(xml);
                }
            }
        }
    }
    builds
}

#[cfg(test)]
mod tests {
    use super::*;
    use base64::Engine as _;
    use std::collections::HashMap;
    use std::io::Write;

    const XML: &str = "<?xml version=\"1.0\"?>\n<PathOfBuilding2>\n\t<Build level=\"90\" className=\"Ranger\" ascendClassName=\"Deadeye\">\n\t</Build>\n</PathOfBuilding2>\n";

    fn code(xml: &str) -> String {
        let mut packer = flate2::write::ZlibEncoder::new(Vec::new(), flate2::Compression::default());
        packer.write_all(xml.as_bytes()).unwrap();
        base64::engine::general_purpose::URL_SAFE.encode(packer.finish().unwrap())
    }

    fn other_xml() -> String {
        XML.replace("Ranger", "Witch").replace("Deadeye", "Infernalist")
    }

    /// Two of PoB's sites as Links.lua matches them, https:// included as PoB's patterns ask: pobb.in and Maxroll's
    /// PoB links.
    fn matcher(asked: &mut Vec<Vec<String>>) -> impl FnMut(&[String]) -> Result<Vec<Match>> + '_ {
        move |links: &[String]| {
            asked.push(links.to_vec());
            Ok(links
                .iter()
                .enumerate()
                .filter_map(|(index, link)| {
                    if let Some(id) = link.strip_prefix("https://pobb.in/") {
                        Some(Match { index, link: link.clone(), site: "pobb.in".to_string(), url: format!("https://pobb.in/pob/{id}") })
                    } else {
                        link.strip_prefix("https://maxroll.gg/poe2/pob/").map(|id| Match { index, link: link.clone(), site: "Maxroll".to_string(), url: format!("https://maxroll.gg/poe2/api/pob/{id}") })
                    }
                })
                .collect())
        }
    }

    fn ok(body: &str) -> Fetched {
        Fetched { status: 200, challenge: false, body: body.to_string() }
    }

    fn web(pages: &[(&str, Fetched)]) -> (HashMap<String, Fetched>, Vec<String>) {
        (pages.iter().map(|(url, fetched)| (url.to_string(), fetched.clone())).collect(), Vec::new())
    }

    fn run(pasted: &str, pages: &[(&str, Fetched)]) -> (Result<Option<String>>, Vec<String>) {
        let (pages, mut fetched) = web(pages);
        let mut asked = Vec::new();
        let result = resolve(pasted, &mut matcher(&mut asked), &mut |url| {
            fetched.push(url.to_string());
            pages.get(url).cloned().ok_or_else(|| Error::new(format!("nothing at {url} in this test")))
        });
        (result, fetched)
    }

    fn error(result: Result<Option<String>>) -> String {
        result.expect_err("an error").to_string()
    }

    #[test]
    fn codes_and_xml_are_not_links() {
        assert!(!looks_like_link(&code(XML)));
        assert!(!looks_like_link(XML.trim()));
        assert!(!looks_like_link("eNrtfVtz+/c/a/b"));
        assert!(!looks_like_link("pobb.in"));
        assert!(looks_like_link("https://pobb.in/abc"));
        assert!(looks_like_link("HTTP://pobb.in/abc"));
        assert!(looks_like_link("pobb.in/abc"));
        assert!(looks_like_link("www.maxroll.gg/poe2/pob/x1"));
        let (result, fetched) = run(&format!("  {}  ", code(XML)), &[]);
        assert!(result.expect("no error").is_none());
        assert!(fetched.is_empty());
    }

    #[test]
    fn a_link_pob_knows_downloads_its_code() {
        let (result, fetched) = run(" https://pobb.in/AbC_1 ", &[("https://pobb.in/pob/AbC_1", ok(&format!("{}\n", code(XML))))]);
        assert_eq!(result.expect("the build").as_deref(), Some(XML));
        assert_eq!(fetched, ["https://pobb.in/pob/AbC_1"]);
        // Without https://, or with http://, as well: the link PoB's list is asked about has https://
        for link in ["pobb.in/AbC_1", "http://pobb.in/AbC_1"] {
            let (result, fetched) = run(link, &[("https://pobb.in/pob/AbC_1", ok(&code(XML)))]);
            assert_eq!(result.expect("the build").as_deref(), Some(XML));
            assert_eq!(fetched, ["https://pobb.in/pob/AbC_1"]);
        }
    }

    #[test]
    fn pages_without_a_build_are_turned_away_before_any_download() {
        for link in ["https://mobalytics.gg/poe-2/builds/shadow-daggers-league-starter", "mobalytics.gg/poe-2/builds/x"] {
            let (result, fetched) = run(link, &[]);
            assert!(error(result).contains("Mobalytics"));
            assert!(fetched.is_empty());
        }
        let (result, fetched) = run("https://maxroll.gg/poe2/planner/abc123", &[]);
        assert!(error(result).contains("planner"));
        assert!(fetched.is_empty());
    }

    #[test]
    fn a_guide_page_with_one_build_link_leads_to_that_build() {
        let guide = "https://maxroll.gg/poe2/build-guides/deadeye";
        let page = r#"<a href="/poe2/pob/k9">Path of Building</a> <a href='https://maxroll.gg/poe2/pob/k9'>again</a> <a href="/poe2/planner/zz">planner</a>"#;
        let (result, fetched) = run(guide, &[(guide, ok(page)), ("https://maxroll.gg/poe2/api/pob/k9", ok(&code(XML)))]);
        assert_eq!(result.expect("the build").as_deref(), Some(XML));
        assert_eq!(fetched, [guide, "https://maxroll.gg/poe2/api/pob/k9"]);
        // A link written out in a script's JSON is found too
        let page = r#"<script>{"pob":"https:\/\/pobb.in\/Zy9"}</script>"#;
        let (result, _) = run("https://example.com/guide", &[("https://example.com/guide", ok(page)), ("https://pobb.in/pob/Zy9", ok(&code(XML)))]);
        assert_eq!(result.expect("the build").as_deref(), Some(XML));
    }

    #[test]
    fn a_page_with_several_builds_asks_which_one() {
        let page = r#"<a href="https://pobb.in/one">a</a> <a href="https://pobb.in/two">b</a>"#;
        let (result, fetched) = run("https://example.com/guide", &[("https://example.com/guide", ok(page))]);
        let message = error(result);
        assert!(message.contains("2 builds") && message.contains("pobb.in/one") && message.contains("pobb.in/two"), "{message}");
        assert_eq!(fetched.len(), 1);
    }

    #[test]
    fn a_page_that_shows_a_code_gives_that_build() {
        let page = format!("<pre>{}</pre><img src=\"data:image/png;base64,iVBORw0KGgo{}\">", code(XML), "A".repeat(300));
        let (result, _) = run("https://example.com/guide", &[("https://example.com/guide", ok(&page))]);
        assert_eq!(result.expect("the build").as_deref(), Some(XML));
        // The same code twice is one build; two different ones aren't
        let page = format!("{0} {0} {1}", code(XML), code(&other_xml()));
        let (result, _) = run("https://example.com/guide", &[("https://example.com/guide", ok(&page))]);
        assert!(error(result).contains("2 build codes"));
        let (result, _) = run("https://example.com/guide", &[("https://example.com/guide", ok("<p>nothing here</p>"))]);
        assert!(error(result).contains("no Path of Building build on that page"));
    }

    #[test]
    fn what_went_wrong_is_said_plainly() {
        let build = "https://pobb.in/pob/x";
        let cases = [
            (Fetched { status: 404, challenge: false, body: String::new() }, "no build at that link"),
            (Fetched { status: 400, challenge: false, body: "Failed to fetch profile.".to_string() }, "no build at that link"),
            (Fetched { status: 429, challenge: false, body: String::new() }, "try again in a minute"),
            (Fetched { status: 503, challenge: false, body: String::new() }, "had a problem (error 503)"),
            (Fetched { status: 403, challenge: true, body: String::new() }, "lets only browsers in"),
            (Fetched { status: 403, challenge: false, body: "<title>Just a moment...</title>".to_string() }, "lets only browsers in"),
            (ok("<html>not a code</html>"), "answered, but not with a Path of Building build"),
        ];
        for (fetched, expected) in cases {
            let (result, _) = run("https://pobb.in/x", &[(build, fetched)]);
            let message = error(result);
            assert!(message.contains(expected), "{message}");
        }
        let (result, _) = run("https://example.com/gone", &[("https://example.com/gone", Fetched { status: 404, challenge: false, body: String::new() })]);
        assert!(error(result).contains("example.com says that page doesn't exist"));
    }

    #[test]
    fn addresses_on_a_page_are_made_whole_and_listed_once() {
        let base = Url::parse("https://maxroll.gg/poe2/build-guides/x").unwrap();
        let page = r#"<a HREF="/poe2/pob/a?x=1&amp;y=2">x</a> <a href="pob/b">y</a> see https://pobb.in/c. and (https://pobb.in/c) <a href="/poe2/pob/a?x=1&y=2">z</a> <a href=nothing>"#;
        assert_eq!(
            addresses_on(page, &base),
            ["https://maxroll.gg/poe2/pob/a?x=1&y=2", "https://maxroll.gg/poe2/build-guides/pob/b", "https://pobb.in/c"]
        );
    }
}
