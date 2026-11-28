// Creates a test collection. cargo run --example seed -- DIR [NOTES]
// With NOTES > 4 it builds a big multi-deck collection for benchmarks.
use anki::collection::CollectionBuilder;
use anki::decks::DeckId;
fn main() {
    let dir = std::path::PathBuf::from(std::env::args().nth(1).expect("dir"));
    let n: usize = std::env::args().nth(2).and_then(|s| s.parse().ok()).unwrap_or(4);
    std::fs::create_dir_all(dir.join("collection.media")).unwrap();
    std::fs::write(dir.join("collection.media/dot.png"), [0x89u8, b'P', b'N', b'G', 13, 10, 26, 10]).unwrap();
    let mut col = CollectionBuilder::new(dir.join("collection.anki2"))
        .set_media_paths(dir.join("collection.media"), dir.join("collection.media.db2"))
        .build().unwrap();
    let nt = col.get_notetype_by_name("Basic").unwrap().unwrap();
    if n <= 4 {
        for (f, b) in [("hund", "dog"), ("katt", "cat <img src=\"dot.png\">"), ("häst", "horse"), ("{{c1::x}}", "cloze-ish text")] {
            let mut note = nt.new_note();
            note.set_field(0, f).unwrap();
            note.set_field(1, b).unwrap();
            col.add_note(&mut note, DeckId(1)).unwrap();
        }
    } else {
        let mut decks = vec![];
        for i in 0..8 {
            decks.push(col.get_or_create_normal_deck(&format!("Lang::Deck {i}")).unwrap().id);
        }
        let mut reqs: Vec<anki::notes::AddNoteRequest> = (0..n)
            .map(|i| {
                let mut note = nt.new_note();
                note.set_field(0, format!("<b>Word {i}</b><br><i>example sentence number {i} with some text</i>")).unwrap();
                note.set_field(1, format!("<div>Meaning {i}</div><ul><li>one</li><li>two</li></ul>")).unwrap();
                anki::notes::AddNoteRequest { note, deck_id: decks[i % 8] }
            })
            .collect();
        col.add_notes(&mut reqs).unwrap();
    }
    println!("seeded {} with {n} notes", dir.display());
}
