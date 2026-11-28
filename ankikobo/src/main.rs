// ankikobo: a tiny front end to Anki's own Rust engine (rslib), meant to be
// driven by a KOReader plugin on a Kobo e-reader.
//
// Two ways to use it:
//
//   ankikobo --dir DIR <command> [--key value ...]
//       Runs one command and prints one JSON object. Handy for testing.
//
//   ankikobo --dir DIR serve [--socket /tmp/ankikobo.sock] [--idle 900] [--warm]
//       Keeps the collection open and answers requests on a Unix socket.
//       (Not TCP: a Kobo's loopback interface is down unless Wi-Fi is on.)
//       Each request is one line of JSON, e.g. {"cmd":"next","deck":1},
//       and gets one line of JSON back. This is what the plugin uses: it is
//       fast, and undo works because the undo history lives in memory.
//       The server quits after --idle seconds without requests, or on
//       {"cmd":"quit"}. A lock on SOCKET.lock keeps it to one instance.
//
// Errors come back as {"error": "..."} (and exit status 1 in one-shot mode).
//
// Data layout inside --dir:
//   collection.anki2        the Anki collection (SQLite)
//   collection.media/       media files
//   collection.media.db2    media sync state
//   auth.json               AnkiWeb sync key (never the password)

use std::fs;
use std::io::BufRead;
use std::io::BufReader;
use std::io::Read;
use std::io::Write;
use std::os::fd::FromRawFd;
use std::os::fd::OwnedFd;
use std::os::unix::net::UnixListener;
use std::os::unix::net::UnixStream;
use std::path::PathBuf;
use std::sync::atomic::AtomicI64;
use std::sync::atomic::Ordering;
use std::sync::Arc;
use std::time::Duration;
use std::time::SystemTime;
use std::time::UNIX_EPOCH;

use anki::card_rendering::strip_av_tags;
use anki::collection::Collection;
use anki::collection::CollectionBuilder;
use anki::prelude::AnkiError;
use anki::prelude::I18n;
use anki::search::SortMode;
use anki::services::CardRenderingService;
use anki::services::CollectionService;
use anki::services::DecksService;
use anki::services::SchedulerService;
use anki::sync::collection::normal::SyncActionRequired;
use anki::sync::login::sync_login;
use anki::sync::login::SyncAuth;
use anki_proto::card_rendering::rendered_template_node::Value as NodeValue;
use anki_proto::card_rendering::RenderExistingCardRequest;
use anki_proto::card_rendering::RenderedTemplateNode;
use anki_proto::decks::DeckTreeNode;
use anki_proto::decks::DeckTreeRequest;
use anki_proto::scheduler::card_answer::Rating;
use anki_proto::scheduler::queued_cards::Queue;
use anki_proto::scheduler::CardAnswer;
use anki_proto::scheduler::GetQueuedCardsRequest;
use anyhow::anyhow;
use anyhow::bail;
use anyhow::Context;
use anyhow::Result;
use serde::Deserialize;
use serde::Serialize;
use serde_json::json;
use serde_json::Map;
use serde_json::Value;

type Params = Map<String, Value>;

#[derive(Serialize, Deserialize, Clone)]
struct Auth {
    username: String,
    hkey: String,
    /// Set when AnkiWeb (or a custom server) tells us to use another host.
    endpoint: Option<String>,
    /// Custom sync server, e.g. a self-hosted one. None means AnkiWeb.
    #[serde(default)]
    server: Option<String>,
}

struct App {
    dir: PathBuf,
    rt: tokio::runtime::Runtime,
    /// Created on first use: only login and sync need it, and building it
    /// (TLS setup, certificate store) would slow down every start.
    client: Option<reqwest::Client>,
    col: Option<Collection>,
    /// Deck the collection is known to be set to, to skip a lookup per answer.
    current_deck: Option<i64>,
    /// Deck list computed ahead of time (serve --warm), used once.
    deck_cache: Option<Value>,
}

fn main() {
    // First thing, before anything here opens files of its own (the async
    // runtime opens some as soon as it is created).
    close_inherited_fds();
    let raw: Vec<String> = std::env::args().skip(1).collect();
    let (pos, mut params) = parse_args(raw);
    let dir = PathBuf::from(
        params
            .remove("dir")
            .and_then(|v| v.as_str().map(str::to_string))
            .unwrap_or_else(|| ".".into()),
    );
    let cmd = pos.first().cloned().unwrap_or_else(|| "help".into());

    let result = App::new(dir).and_then(|mut app| {
        if cmd == "serve" {
            app.serve(&params).map(|_| json!({ "ok": true }))
        } else {
            if cmd == "login" {
                read_login_from_stdin(&mut params)?;
            }
            let out = app.handle(&cmd, &params);
            app.close();
            out
        }
    });
    match result {
        Ok(v) => println!("{v}"),
        Err(e) => {
            println!("{}", json!({ "error": format!("{e:#}") }));
            std::process::exit(1);
        }
    }
}

/// `--key value` pairs become params; numbers stay numbers; a flag with no
/// value becomes `true`. Other words are positional.
fn parse_args(raw: Vec<String>) -> (Vec<String>, Params) {
    let mut pos = vec![];
    let mut params = Params::new();
    let mut it = raw.into_iter().peekable();
    while let Some(a) = it.next() {
        if let Some(k) = a.strip_prefix("--") {
            let val = match it.peek() {
                Some(n) if !n.starts_with("--") => {
                    let n = it.next().unwrap();
                    n.parse::<i64>().map(Value::from).unwrap_or(Value::String(n))
                }
                _ => Value::Bool(true),
            };
            // --full-upload and full_upload mean the same thing
            params.insert(k.replace('-', "_"), val);
        } else {
            pos.push(a);
        }
    }
    (pos, params)
}

/// One-shot `login` reads "username\npassword" from stdin, so the password
/// never shows up in the process list.
fn read_login_from_stdin(params: &mut Params) -> Result<()> {
    let mut input = String::new();
    std::io::stdin().read_to_string(&mut input)?;
    let mut lines = input.lines();
    params.insert("username".into(), lines.next().unwrap_or("").trim().into());
    params.insert("password".into(), lines.next().unwrap_or("").into());
    Ok(())
}

fn p_int(p: &Params, k: &str) -> Result<Option<i64>> {
    match p.get(k) {
        None | Some(Value::Null) => Ok(None),
        // Lua JSON encoders may send big ids as floats (1.7958e+12)
        Some(Value::Number(n)) => n
            .as_i64()
            .or_else(|| n.as_f64().filter(|f| f.fract() == 0.0).map(|f| f as i64))
            .map(Some)
            .context(format!("{k} must be a whole number")),
        Some(Value::String(s)) => s.parse().map(Some).context(format!("{k} must be a number")),
        _ => bail!("{k} must be a number"),
    }
}

fn p_str<'a>(p: &'a Params, k: &str) -> Option<&'a str> {
    p.get(k).and_then(Value::as_str)
}

fn p_bool(p: &Params, k: &str) -> bool {
    matches!(p.get(k), Some(Value::Bool(true)))
}

fn now_millis() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0)
}

fn join_nodes(nodes: &[RenderedTemplateNode]) -> String {
    let mut s = String::new();
    for n in nodes {
        match &n.value {
            Some(NodeValue::Text(t)) => s.push_str(t),
            Some(NodeValue::Replacement(r)) => s.push_str(&r.current_text),
            None => {}
        }
    }
    strip_av_tags(s)
}

fn deck_json(node: &DeckTreeNode) -> Value {
    json!({
        "id": node.deck_id,
        "name": node.name,
        "new": node.new_count,
        "learn": node.learn_count,
        "review": node.review_count,
        "collapsed": node.collapsed,
        "children": node.children.iter().map(deck_json).collect::<Vec<_>>(),
    })
}

impl App {
    fn new(dir: PathBuf) -> Result<App> {
        Ok(App {
            dir,
            // one thread is plenty: requests are handled one at a time
            rt: tokio::runtime::Builder::new_current_thread()
                .enable_all()
                .build()?,
            client: None,
            col: None,
            current_deck: None,
            deck_cache: None,
        })
    }

    fn client(&mut self) -> Result<reqwest::Client> {
        if self.client.is_none() {
            self.client = Some(reqwest::Client::builder().http1_only().build()?);
        }
        Ok(self.client.clone().unwrap())
    }

    fn handle(&mut self, cmd: &str, p: &Params) -> Result<Value> {
        // Anything that may change the collection makes the cached deck list
        // stale; anything besides reviewing may change the current deck.
        if cmd == "decks" {
            if let Some(cached) = self.deck_cache.take() {
                return Ok(cached);
            }
        } else if !matches!(cmd, "ping" | "version" | "status") {
            self.deck_cache = None;
            if !matches!(cmd, "next" | "answer") {
                self.current_deck = None;
            }
        }
        match cmd {
            "login" => self.login(p),
            "logout" => self.logout(),
            "status" => self.status(),
            "sync" => self.sync(p),
            "decks" => self.decks(),
            "next" => self.next(p_int(p, "deck")?),
            "answer" => self.answer(p),
            "undo" => self.undo(p_int(p, "deck")?),
            "close" => {
                self.close();
                Ok(json!({ "ok": true }))
            }
            "ping" => Ok(json!({ "ok": true })),
            "version" => Ok(json!({
                "ankikobo": env!("CARGO_PKG_VERSION"),
                "anki": anki::version::version(),
            })),
            _ => bail!("unknown command '{cmd}' (try login, logout, status, sync, decks, next, answer, undo, version, serve)"),
        }
    }

    // ---- collection ---------------------------------------------------

    fn col(&mut self) -> Result<&mut Collection> {
        if self.col.is_none() {
            let media = self.dir.join("collection.media");
            fs::create_dir_all(&media)
                .with_context(|| format!("cannot create {}", media.display()))?;
            let col = CollectionBuilder::new(self.dir.join("collection.anki2"))
                .set_media_paths(media, self.dir.join("collection.media.db2"))
                .set_tr(I18n::template_only())
                .build()
                .map_err(|e| anyhow!("cannot open collection: {e}"))?;
            self.col = Some(col);
        }
        Ok(self.col.as_mut().unwrap())
    }

    fn close(&mut self) {
        self.current_deck = None;
        self.deck_cache = None;
        if let Some(col) = self.col.take() {
            let _ = col.close(None);
        }
    }

    // ---- auth ---------------------------------------------------------

    fn auth_path(&self) -> PathBuf {
        self.dir.join("auth.json")
    }

    fn load_auth(&self) -> Result<Auth> {
        let raw = fs::read_to_string(self.auth_path())
            .map_err(|_| anyhow!("not logged in to AnkiWeb"))?;
        Ok(serde_json::from_str(&raw)?)
    }

    fn save_auth(&self, auth: &Auth) -> Result<()> {
        fs::create_dir_all(&self.dir)?;
        let tmp = self.dir.join("auth.json.tmp");
        fs::write(&tmp, serde_json::to_string(auth)?)?;
        fs::rename(tmp, self.auth_path())?;
        Ok(())
    }

    fn sync_auth(auth: &Auth) -> Result<SyncAuth> {
        let endpoint = auth
            .endpoint
            .as_deref()
            .or(auth.server.as_deref())
            .map(|e| reqwest::Url::parse(e).and_then(|u| u.join("./")))
            .transpose()
            .context("bad sync server address")?;
        Ok(SyncAuth {
            hkey: auth.hkey.clone(),
            endpoint,
            io_timeout_secs: None,
        })
    }

    fn login(&mut self, p: &Params) -> Result<Value> {
        let username = p_str(p, "username").unwrap_or("").trim().to_string();
        let password = p_str(p, "password").unwrap_or("").to_string();
        if username.is_empty() || password.is_empty() {
            bail!("username and password are required");
        }
        let server = p_str(p, "server").filter(|s| !s.is_empty()).map(str::to_string);
        let client = self.client()?;
        let auth = self
            .rt
            .block_on(sync_login(username.clone(), password, server.clone(), client))
            .map_err(anki_err)?;
        self.save_auth(&Auth {
            username: username.clone(),
            hkey: auth.hkey,
            endpoint: None,
            server,
        })?;
        Ok(json!({ "ok": true, "username": username }))
    }

    fn logout(&mut self) -> Result<Value> {
        let _ = fs::remove_file(self.auth_path());
        Ok(json!({ "ok": true }))
    }

    fn status(&mut self) -> Result<Value> {
        let auth = self.load_auth().ok();
        let col = self.col()?;
        let cards = col.search_cards("", SortMode::NoOrder)?.len();
        let pending = col.sync_status_offline()?;
        Ok(json!({
            "logged_in": auth.is_some(),
            "username": auth.map(|a| a.username),
            "cards": cards,
            "local_changes": format!("{pending:?}"),
        }))
    }

    // ---- sync ---------------------------------------------------------

    /// Normal two-way sync. A full sync only happens when asked for with
    /// full_download / full_upload, or automatically when this device has
    /// no cards yet (first sync), where downloading cannot lose anything.
    fn sync(&mut self, p: &Params) -> Result<Value> {
        let mut auth = self.load_auth()?;
        let force_down = p_bool(p, "full_download");
        let force_up = p_bool(p, "full_upload");
        let rt_client = self.client()?;

        let mut message = String::new();
        let kind = if force_down {
            "full-download"
        } else if force_up {
            "full-upload"
        } else {
            let sync_auth = Self::sync_auth(&auth)?;
            self.col()?;
            let col = self.col.as_mut().unwrap();
            let empty = col.search_cards("", SortMode::NoOrder)?.is_empty();
            let fut = col.normal_sync(sync_auth, rt_client.clone());
            log(&format!("sync: two-way sync started (this device has {}cards)", if empty { "no " } else { "" }));
            let out = self.rt.block_on(fut).map_err(anki_err)?;
            message = out.server_message.clone();
            if let Some(ep) = out.new_endpoint.clone() {
                auth.endpoint = Some(ep);
                self.save_auth(&auth)?;
            }
            match out.required {
                SyncActionRequired::FullSyncRequired {
                    upload_ok,
                    download_ok,
                } => {
                    if empty && download_ok {
                        "full-download"
                    } else {
                        return Ok(json!({
                            "ok": false,
                            "full_sync_required": true,
                            "upload_ok": upload_ok,
                            "download_ok": download_ok,
                            "server_message": message,
                        }));
                    }
                }
                _ => "normal",
            }
        };

        if kind != "normal" {
            // full syncs consume the collection; it is reopened on next use
            self.col()?;
            let col = self.col.take().unwrap();
            let sync_auth = Self::sync_auth(&auth)?;
            let res = if kind == "full-download" {
                self.rt.block_on(col.full_download(sync_auth, rt_client))
            } else {
                self.rt.block_on(col.full_upload(sync_auth, rt_client))
            };
            log(&format!("sync: {kind} started"));
            res.map_err(anki_err)?;
        }
        log(&format!("sync: {kind} done, syncing media"));

        let mut media_error = None;
        if !p_bool(p, "no_media") {
            if let Err(e) = self.sync_media(&auth) {
                media_error = Some(format!("{e:#}"));
            }
        }
        Ok(json!({
            "ok": true,
            "kind": kind,
            "server_message": message,
            "media_error": media_error,
        }))
    }

    fn sync_media(&mut self, auth: &Auth) -> Result<()> {
        let sync_auth = Self::sync_auth(auth)?;
        let client = self.client()?;
        self.col()?;
        let col = self.col.as_ref().unwrap();
        let mgr = col.media()?;
        let progress = col.new_progress_handler();
        self.rt
            .block_on(mgr.sync_media(progress, sync_auth, client, None))
            .map_err(anki_err)?;
        Ok(())
    }

    // ---- reviewing ----------------------------------------------------

    fn decks(&mut self) -> Result<Value> {
        let col = self.col()?;
        let tree = DecksService::deck_tree(
            col,
            DeckTreeRequest {
                now: now_millis() / 1000,
            },
        )?;
        Ok(json!({ "decks": tree.children.iter().map(deck_json).collect::<Vec<_>>() }))
    }

    fn select_deck(&mut self, deck: Option<i64>) -> Result<()> {
        if let Some(did) = deck {
            if self.current_deck == Some(did) {
                return Ok(());
            }
            let col = self.col()?;
            let current = DecksService::get_current_deck(col)?.id;
            if current != did {
                let _ = DecksService::set_current_deck(col, anki_proto::decks::DeckId { did })?;
            }
            self.current_deck = Some(did);
        }
        Ok(())
    }

    fn next(&mut self, deck: Option<i64>) -> Result<Value> {
        self.select_deck(deck)?;
        next_card(self.col()?)
    }

    fn answer(&mut self, p: &Params) -> Result<Value> {
        let card_id = p_int(p, "card")?.context("card is required")?;
        let rating = p_int(p, "rating")?.context("rating 1-4 is required")?;
        let ms = p_int(p, "ms")?.unwrap_or(0).clamp(0, 60_000) as u32;
        self.select_deck(p_int(p, "deck")?)?;
        let col = self.col()?;

        let queued = SchedulerService::get_queued_cards(
            col,
            GetQueuedCardsRequest {
                fetch_limit: 1,
                intraday_learning_only: false,
            },
        )?;
        let top = queued
            .cards
            .into_iter()
            .next()
            .context("no card is due any more")?;
        let card = top.card.context("missing card")?;
        if card.id != card_id {
            bail!("that card is no longer next in the queue; reload");
        }
        let states = top.states.context("missing scheduling states")?;
        let (new_state, rating_enum) = match rating {
            1 => (states.again, Rating::Again),
            2 => (states.hard, Rating::Hard),
            3 => (states.good, Rating::Good),
            4 => (states.easy, Rating::Easy),
            _ => bail!("rating must be 1 (again) to 4 (easy)"),
        };
        let _ = SchedulerService::answer_card(
            col,
            CardAnswer {
                card_id,
                current_state: states.current,
                new_state,
                rating: rating_enum as i32,
                answered_at_millis: now_millis(),
                milliseconds_taken: ms,
            },
        )?;
        next_card(col)
    }

    fn undo(&mut self, deck: Option<i64>) -> Result<Value> {
        let col = self.col()?;
        let out = CollectionService::undo(col).map_err(|_| anyhow!("nothing to undo"))?;
        self.select_deck(deck)?;
        let mut next = next_card(self.col()?)?;
        next["undone"] = json!(out.operation);
        Ok(next)
    }

    // ---- server -------------------------------------------------------

    fn serve(&mut self, p: &Params) -> Result<()> {
        let sock = PathBuf::from(p_str(p, "socket").unwrap_or("/tmp/ankikobo.sock"));
        let idle = p_int(p, "idle")?.unwrap_or(900).max(10);

        // one instance at a time: the lock is released when the process ends
        let lock_path = sock.with_extension("lock");
        let lock = fs::File::create(&lock_path)
            .with_context(|| format!("cannot create {}", lock_path.display()))?;
        if lock.try_lock().is_err() {
            bail!("already running");
        }
        let _ = fs::remove_file(&sock); // left over from a crash
        let listener = UnixListener::bind(&sock)
            .with_context(|| format!("cannot listen on {}", sock.display()))?;
        // Open the collection up front so the first request is fast and a
        // broken collection is reported at start-up.
        self.col()?;
        if p_bool(p, "warm") {
            // Started early (e.g. while KOReader is still loading): get the
            // deck list ready, and build the review queue of the deck that
            // was studied last, which is usually the next one studied.
            self.deck_cache = self.decks().ok();
            let col = self.col()?;
            let _ = SchedulerService::get_queued_cards(
                col,
                GetQueuedCardsRequest {
                    fetch_limit: 2,
                    intraday_learning_only: false,
                },
            );
        }

        let last = Arc::new(AtomicI64::new(now_millis()));
        {
            // Idle watchdog: pokes the server with a quit request. The server
            // ignores the poke if a request came in meanwhile, so keep going.
            let last = last.clone();
            let sock = sock.clone();
            std::thread::spawn(move || loop {
                std::thread::sleep(Duration::from_secs(5));
                if now_millis() - last.load(Ordering::Relaxed) > idle * 1000 {
                    if let Ok(mut s) = UnixStream::connect(&sock) {
                        let _ = s.write_all(b"{\"cmd\":\"quit\",\"idle\":true}\n");
                    }
                }
            });
        }
        println!("{}", json!({ "listening": sock.display().to_string() }));
        let _ = std::io::stdout().flush();

        for stream in listener.incoming() {
            let Ok(stream) = stream else { continue };
            if self.serve_conn(stream, &last) {
                break;
            }
        }
        self.close();
        let _ = fs::remove_file(&sock);
        drop(lock);
        Ok(())
    }

    /// Handles one connection (possibly several requests). Returns true when
    /// the server should stop.
    fn serve_conn(&mut self, stream: UnixStream, last: &AtomicI64) -> bool {
        let _ = stream.set_read_timeout(Some(Duration::from_secs(120)));
        let Ok(mut writer) = stream.try_clone() else { return false };
        let reader = BufReader::new(stream);
        for line in reader.lines() {
            let Ok(line) = line else { break };
            if line.trim().is_empty() {
                continue;
            }
            let mut quit = false;
            let reply = match serde_json::from_str::<Params>(&line) {
                Ok(req) => {
                    let cmd = p_str(&req, "cmd").unwrap_or("").to_string();
                    if cmd == "quit" {
                        // the watchdog's own poke must not count as activity
                        let idle_quit = p_bool(&req, "idle");
                        if !idle_quit || now_millis() - last.load(Ordering::Relaxed) > 10_000 {
                            quit = true;
                            // close before replying, so the caller knows the
                            // files are safe (e.g. before USB mass storage)
                            self.close();
                        }
                        json!({ "ok": quit })
                    } else {
                        last.store(now_millis(), Ordering::Relaxed);
                        let r = self.handle(&cmd, &req).unwrap_or_else(|e| {
                            log(&format!("{cmd} failed: {e:#}"));
                            json!({ "error": format!("{e:#}") })
                        });
                        last.store(now_millis(), Ordering::Relaxed);
                        r
                    }
                }
                Err(e) => json!({ "error": format!("bad request: {e}") }),
            };
            if writer
                .write_all(format!("{reply}\n").as_bytes())
                .is_err()
            {
                break;
            }
            if quit {
                return true;
            }
        }
        false
    }
}

/// An Anki error in plain words (what Anki itself would show). The
/// technical detail goes to helper.log.
fn anki_err(e: AnkiError) -> anyhow::Error {
    log(&format!("anki error: {e:?}"));
    anyhow!("{}", e.message(&I18n::template_only()))
}

/// One line in helper.log (stderr), with the UTC time.
fn log(msg: &str) {
    let secs = now_millis() / 1000;
    eprintln!(
        "{:02}:{:02}:{:02} UTC {msg}",
        secs / 3600 % 24,
        secs / 60 % 60,
        secs % 60
    );
}

/// The helper is started from KOReader, so it inherits KOReader's open files,
/// including the touchscreen and buttons, which KOReader holds exclusively.
/// If the helper outlived KOReader while holding them, the Kobo's own
/// software would get no input. Keep only stdin/stdout/stderr.
/// Must run before this process opens anything itself.
fn close_inherited_fds() {
    let fds: Vec<i32> = match fs::read_dir("/proc/self/fd") {
        Ok(dir) => dir
            .filter_map(|e| e.ok()?.file_name().to_str()?.parse().ok())
            .collect(),
        Err(_) => return,
    };
    for fd in fds.into_iter().filter(|fd| *fd > 2) {
        // The directory listing's own descriptor is closed by now; closing
        // it again just fails. Nothing else has been opened yet.
        if std::path::Path::new(&format!("/proc/self/fd/{fd}")).exists() {
            drop(unsafe { OwnedFd::from_raw_fd(fd) });
        }
    }
}

fn next_card(col: &mut Collection) -> Result<Value> {
    let queued = SchedulerService::get_queued_cards(
        col,
        GetQueuedCardsRequest {
            fetch_limit: 2,
            intraday_learning_only: false,
        },
    )?;
    let counts = json!({
        "new": queued.new_count,
        "learn": queued.learning_count,
        "review": queued.review_count,
    });
    let mut cards = queued.cards.into_iter();
    let Some(top) = cards.next() else {
        return Ok(json!({ "done": true, "counts": counts }));
    };
    // The card after this one is usually what comes next whatever the
    // rating, so the plugin can lay out its question in advance. It checks
    // the id, so a different card (e.g. a learning card fell due) is fine.
    let upcoming = match cards.next().and_then(|c| c.card) {
        Some(next) => {
            let r = CardRenderingService::render_existing_card(
                col,
                RenderExistingCardRequest {
                    card_id: next.id,
                    browser: false,
                    partial_render: false,
                },
            )?;
            json!({ "card_id": next.id, "question": join_nodes(&r.question_nodes), "css": r.css })
        }
        None => Value::Null,
    };
    let card = top.card.context("missing card")?;
    let states = top.states.context("missing scheduling states")?;
    let labels = SchedulerService::describe_next_states(col, states)?.vals;
    let rendered = CardRenderingService::render_existing_card(
        col,
        RenderExistingCardRequest {
            card_id: card.id,
            browser: false,
            partial_render: false,
        },
    )?;
    let queue = match Queue::try_from(top.queue).unwrap_or(Queue::New) {
        Queue::New => "new",
        Queue::Learning => "learn",
        Queue::Review => "review",
    };
    Ok(json!({
        "done": false,
        "card_id": card.id,
        "queue": queue,
        "counts": counts,
        "buttons": labels,
        "question": join_nodes(&rendered.question_nodes),
        "answer": join_nodes(&rendered.answer_nodes),
        "css": rendered.css,
        "ord": card.template_idx,
        "upcoming": upcoming,
    }))
}
