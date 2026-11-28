// Local Anki sync server for testing (never talks to AnkiWeb).
// SYNC_USER1=user:pass SYNC_BASE=/tmp/x SYNC_PORT=27701
fn main() {
    let _ = anki::sync::http_server::SimpleServer::run();
}
