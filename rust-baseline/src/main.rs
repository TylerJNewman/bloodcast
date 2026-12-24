use std::cmp::Ordering;
use std::collections::HashMap;
use std::env;
use std::fs;
use std::process;
use std::time::{Instant, SystemTime, UNIX_EPOCH};

use nucleo_matcher::pattern::{Atom, AtomKind, CaseMatching, Normalization, Pattern};
use nucleo_matcher::{Config, Matcher, Utf32Str, Utf32String};

struct Entry {
    kind: u8,
    id: String,
    name: String,
    name_u32: Utf32String,
    target: String,
    frecency_boost: i64,
    initials: Vec<u8>,
}

struct Index {
    masks: Vec<u32>,
    entries: Vec<Entry>,
}

#[derive(Clone, Copy)]
struct Hit {
    score: i64,
    idx: usize,
    name_len: usize,
}

fn char_bit(b: u8) -> u32 {
    let lo = b.to_ascii_lowercase();
    if lo.is_ascii_lowercase() {
        1u32 << (lo - b'a')
    } else if lo.is_ascii_digit() {
        1u32 << (26 + ((lo - b'0') % 6))
    } else {
        0
    }
}

fn compute_mask(bytes: &[u8]) -> u32 {
    let mut mask = 0u32;
    for &b in bytes {
        if b >= 128 {
            return 0;
        }
        mask |= char_bit(b);
    }
    mask
}

fn compute_entry_mask(name: &str) -> u32 {
    let mut mask = 0u32;
    for &b in name.as_bytes() {
        if b >= 128 {
            return u32::MAX;
        }
        mask |= char_bit(b);
    }
    mask
}

fn extract_initials(name: &str) -> Vec<u8> {
    let bytes = name.as_bytes();
    if bytes.iter().any(|&b| b >= 128) {
        return Vec::new();
    }
    let mut out = Vec::with_capacity(8);
    let n = bytes.len();
    let mut i = 0;
    while i < n {
        while i < n && !bytes[i].is_ascii_alphanumeric() {
            i += 1;
        }
        let ws = i;
        let mut all_upper = true;
        while i < n && bytes[i].is_ascii_alphanumeric() {
            if !bytes[i].is_ascii_uppercase() {
                all_upper = false;
            }
            i += 1;
        }
        let wlen = i - ws;
        if wlen == 0 {
            continue;
        }
        if all_upper && (2..=3).contains(&wlen) {
            for &b in &bytes[ws..i] {
                out.push(b.to_ascii_lowercase());
            }
        } else {
            out.push(bytes[ws].to_ascii_lowercase());
            let mut prev_lower = bytes[ws].is_ascii_lowercase();
            for &b in &bytes[ws + 1..i] {
                if b.is_ascii_uppercase() && prev_lower {
                    out.push(b.to_ascii_lowercase());
                }
                prev_lower = b.is_ascii_lowercase();
            }
        }
    }
    out
}

fn initials_prefix_match(q: &[u8], initials: &[u8]) -> bool {
    if q.len() < 2 || q.len() > initials.len() {
        return false;
    }
    q.iter()
        .zip(initials.iter())
        .all(|(&qb, &ib)| qb.to_ascii_lowercase() == ib)
}

fn starts_with_ci(hay: &str, prefix: &[u8]) -> bool {
    let hb = hay.as_bytes();
    if prefix.is_empty() || prefix.len() > hb.len() {
        return false;
    }
    hb[..prefix.len()]
        .iter()
        .zip(prefix.iter())
        .all(|(&a, &b)| a.to_ascii_lowercase() == b.to_ascii_lowercase())
}

fn frecency_boost(count: u64, last_ts: u64, now_ts: u64) -> i64 {
    if count == 0 {
        return 0;
    }
    let capped = count.min(1_000_000);
    let freq = ((capped as f64).ln_1p() * 60.0) as i64;
    let age_days = now_ts.saturating_sub(last_ts) / 86_400;
    let rec = match age_days {
        0 => 120,
        1..=2 => 80,
        3..=6 => 50,
        7..=29 => 20,
        _ => 0,
    };
    (freq + rec).min(400)
}

fn has_control_byte(s: &str) -> bool {
    s.bytes().any(|b| b < 0x20 || b == 0x7f)
}

fn validate_frecency_id(id: &str) -> Result<(), String> {
    if id.is_empty() {
        return Err("Frecency id cannot be empty".to_string());
    }
    if has_control_byte(id) {
        return Err("Frecency id contains control characters".to_string());
    }
    Ok(())
}

fn load_frecency(path: &str, now_ts: u64) -> Result<HashMap<String, i64>, String> {
    let mut map = HashMap::new();
    if path.is_empty() {
        return Ok(map);
    }
    let raw = fs::read_to_string(path).map_err(|e| format!("Failed to read frecency {path}: {e}"))?;
    for line in raw.lines() {
        if line.is_empty() {
            continue;
        }
        let parts: Vec<&str> = line.split('\t').collect();
        if parts.len() != 3 {
            return Err(format!("Malformed frecency row in {path}"));
        }
        validate_frecency_id(parts[0])?;
        if map.contains_key(parts[0]) {
            return Err(format!("Duplicate frecency id in {path}"));
        }
        let cnt: u64 = parts[1].parse().map_err(|_| format!("Invalid frecency count in {path}"))?;
        let ts: u64 = parts[2].parse().map_err(|_| format!("Invalid frecency timestamp in {path}"))?;
        if cnt == 0 {
            return Err(format!("Zero count in frecency file {path}"));
        }
        map.insert(parts[0].to_string(), frecency_boost(cnt, ts, now_ts));
    }
    Ok(map)
}

fn make_entry_id(kind_s: &str, name: &str, target: &str) -> String {
    if kind_s == "cmd" || target.is_empty() {
        format!("{kind_s}:{name}")
    } else {
        format!("{kind_s}:{target}")
    }
}

fn load_corpus(path: &str, frec: &HashMap<String, i64>) -> Result<Index, String> {
    let raw = fs::read_to_string(path).map_err(|e| format!("Failed to read corpus {path}: {e}"))?;
    let mut entries = Vec::with_capacity(2200);
    let mut masks = Vec::with_capacity(2200);
    for (lineno, line) in raw.lines().enumerate() {
        if line.is_empty() {
            continue;
        }
        let parts: Vec<&str> = line.split('\t').collect();
        if parts.len() != 3 {
            return Err(format!("Malformed corpus row {} in {path}", lineno + 1));
        }
        let kind_s = parts[0];
        let name = parts[1];
        let target = parts[2];
        if name.is_empty() || has_control_byte(name) || has_control_byte(target) {
            return Err(format!("Invalid corpus row {} in {path}", lineno + 1));
        }
        let kind = match kind_s {
            "app" => 0,
            "cmd" => 1,
            "file" => 2,
            _ => return Err(format!("Unknown corpus kind {} on row {} in {path}", kind_s, lineno + 1)),
        };
        let id = make_entry_id(kind_s, name, target);
        let boost = *frec.get(&id).unwrap_or(&0);
        masks.push(compute_entry_mask(name));
        entries.push(Entry {
            kind,
            id,
            name: name.to_string(),
            name_u32: Utf32String::from(name),
            target: target.to_string(),
            frecency_boost: boost,
            initials: extract_initials(name),
        });
    }
    Ok(Index { masks, entries })
}

fn cmp_hit(entries: &[Entry], a: &Hit, b: &Hit) -> Ordering {
    b.score
        .cmp(&a.score)
        .then_with(|| a.name_len.cmp(&b.name_len))
        .then_with(|| entries[a.idx].name.as_bytes().cmp(entries[b.idx].name.as_bytes()))
        .then_with(|| entries[a.idx].target.as_bytes().cmp(entries[b.idx].target.as_bytes()))
        .then_with(|| entries[a.idx].id.as_bytes().cmp(entries[b.idx].id.as_bytes()))
}

fn insert_top_k(entries: &[Entry], top: &mut Vec<Hit>, hit: Hit, limit: usize) {
    if limit == 0 {
        return;
    }
    if top.len() == limit && cmp_hit(entries, &hit, &top[limit - 1]) != Ordering::Less {
        return;
    }
    if top.len() < limit {
        top.push(hit);
    } else {
        top[limit - 1] = hit;
    }
    let mut pos = top.len() - 1;
    while pos > 0 && cmp_hit(entries, &top[pos], &top[pos - 1]) == Ordering::Less {
        top.swap(pos, pos - 1);
        pos -= 1;
    }
}

fn normalize_terms(q: &str, norm: &mut String, terms: &mut Vec<Atom>) {
    norm.clear();
    terms.clear();
    for part in q.split(|c: char| matches!(c, ' ' | '\t' | '\n' | '\r')).filter(|s| !s.is_empty()) {
        if !norm.is_empty() {
            norm.push(' ');
        }
        norm.push_str(part);
        terms.push(Atom::new(
            part,
            CaseMatching::Ignore,
            Normalization::Smart,
            AtomKind::Fuzzy,
            false,
        ));
    }
}

fn score_literal_terms(atoms: &[Atom], hay: Utf32Str<'_>, matcher: &mut Matcher) -> Option<i64> {
    let mut total = 0i64;
    for atom in atoms {
        if let Some(sc) = atom.score(hay, matcher) {
            total += sc as i64;
        } else {
            return None;
        }
    }
    Some(total)
}

fn query_litecast(index: &Index, q: &str, limit: usize) -> Vec<Hit> {
    let q = q.trim();
    if q.is_empty() || limit == 0 {
        return Vec::new();
    }
    let pattern = Pattern::parse(q, CaseMatching::Ignore, Normalization::Smart);
    let mut matcher = Matcher::new(Config::DEFAULT);
    let mut buf = Vec::new();
    let mut scored: Vec<Hit> = Vec::new();
    for (idx, e) in index.entries.iter().enumerate() {
        let hay = Utf32Str::new(&e.name, &mut buf);
        if let Some(s) = pattern.score(hay, &mut matcher) {
            let bias = match e.kind {
                0 => 100,
                1 => 110,
                _ => 0,
            };
            scored.push(Hit {
                score: s as i64 + bias + e.frecency_boost,
                idx,
                name_len: e.name.len(),
            });
        }
    }
    scored.sort_by(|a, b| cmp_hit(&index.entries, a, b));
    scored.truncate(limit);
    scored
}

fn query_engine(
    index: &Index,
    q: &str,
    limit: usize,
    use_bitmask: bool,
    use_structural: bool,
    bounded_top_k: bool,
    matcher: &mut Matcher,
    norm: &mut String,
    atoms: &mut Vec<Atom>,
    scored: &mut Vec<Hit>,
) {
    scored.clear();
    if limit == 0 {
        return;
    }
    normalize_terms(q, norm, atoms);
    if atoms.is_empty() {
        return;
    }
    let qb = norm.as_bytes();
    let single_term = atoms.len() == 1;
    let q_mask = if use_bitmask { compute_mask(qb) } else { 0 };
    for (idx, e) in index.entries.iter().enumerate() {
        if use_bitmask && (index.masks[idx] & q_mask) != q_mask {
            continue;
        }
        if let Some(s) = score_literal_terms(atoms, e.name_u32.slice(..), matcher) {
            let bias = if use_structural {
                if e.kind == 0 || e.kind == 1 { 100 } else { 0 }
            } else {
                match e.kind {
                    0 => 100,
                    1 => 110,
                    _ => 0,
                }
            };
            let mut struct_bonus = 0i64;
            if use_structural {
                if starts_with_ci(&e.name, qb) {
                    struct_bonus += 260;
                    if e.name.len() == qb.len() {
                        struct_bonus += 180;
                    }
                } else if single_term && initials_prefix_match(qb, &e.initials) {
                    struct_bonus += 320;
                    if qb.len() == e.initials.len() {
                        struct_bonus += 120;
                    }
                }
            }
            let hit = Hit {
                score: s + bias + struct_bonus + e.frecency_boost,
                idx,
                name_len: e.name.len(),
            };
            if bounded_top_k {
                insert_top_k(&index.entries, scored, hit, limit);
            } else {
                scored.push(hit);
            }
        }
    }
    if !bounded_top_k {
        scored.sort_by(|a, b| cmp_hit(&index.entries, a, b));
        scored.truncate(limit);
    }
}

fn json_escape(s: &str) -> String {
    let mut out = String::with_capacity(s.len() + 2);
    for c in s.chars() {
        match c {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\u{08}' => out.push_str("\\b"),
            '\u{0c}' => out.push_str("\\f"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            c if (c as u32) < 0x20 => out.push_str(&format!("\\u{:04x}", c as u32)),
            _ => out.push(c),
        }
    }
    out
}

fn sanitize_tsv(s: &str) -> String {
    s.chars()
        .map(|c| if (c as u32) < 0x20 || c as u32 == 0x7f { ' ' } else { c })
        .collect()
}

fn parse_hex4(bytes: &[u8], start: usize) -> Result<u32, String> {
    if start + 4 > bytes.len() {
        return Err("truncated unicode escape".to_string());
    }
    let slice = &bytes[start..start + 4];
    if !slice.iter().all(|b| b.is_ascii_hexdigit()) {
        return Err("invalid hex digit".to_string());
    }
    let hex = std::str::from_utf8(slice).map_err(|_| "bad utf8")?;
    u32::from_str_radix(hex, 16).map_err(|_| "bad hex".to_string())
}

fn parse_json_str(line: &str, mut i: usize) -> Result<(String, usize), String> {
    let bytes = line.as_bytes();
    if i >= bytes.len() || bytes[i] != b'"' {
        return Err("expected quote".to_string());
    }
    i += 1;
    let mut out = String::new();
    while i < bytes.len() {
        let b = bytes[i];
        if b == b'"' {
            return Ok((out, i + 1));
        }
        if b < 0x20 {
            return Err("unescaped control character".to_string());
        }
        if b == b'\\' {
            i += 1;
            if i >= bytes.len() {
                return Err("unterminated escape".to_string());
            }
            match bytes[i] {
                b'"' => { out.push('"'); i += 1; }
                b'\\' => { out.push('\\'); i += 1; }
                b'/' => { out.push('/'); i += 1; }
                b'b' => { out.push('\u{08}'); i += 1; }
                b'f' => { out.push('\u{0c}'); i += 1; }
                b'n' => { out.push('\n'); i += 1; }
                b'r' => { out.push('\r'); i += 1; }
                b't' => { out.push('\t'); i += 1; }
                b'u' => {
                    let code = parse_hex4(bytes, i + 1)?;
                    if (0xD800..=0xDBFF).contains(&code) {
                        if i + 6 >= bytes.len() || bytes[i + 5] != b'\\' || bytes[i + 6] != b'u' {
                            return Err("missing low surrogate".to_string());
                        }
                        let low = parse_hex4(bytes, i + 7)?;
                        if !(0xDC00..=0xDFFF).contains(&low) {
                            return Err("invalid low surrogate".to_string());
                        }
                        let cp = 0x10000 + (((code - 0xD800) << 10) | (low - 0xDC00));
                        let ch = char::from_u32(cp).ok_or("bad surrogate")?;
                        out.push(ch);
                        i += 11;
                    } else if (0xDC00..=0xDFFF).contains(&code) {
                        return Err("unexpected low surrogate".to_string());
                    } else {
                        let ch = char::from_u32(code).ok_or("bad codepoint")?;
                        out.push(ch);
                        i += 5;
                    }
                }
                _ => return Err("invalid escape".to_string()),
            }
        } else {
            let ch = line[i..].chars().next().ok_or("eof")?;
            out.push(ch);
            i += ch.len_utf8();
        }
    }
    Err("unterminated string".to_string())
}

fn parse_jsonl_query(line: &str) -> Result<(String, String), String> {
    let bytes = line.as_bytes();
    let skip_ws = |mut idx: usize| -> usize {
        while idx < bytes.len() && matches!(bytes[idx], b' ' | b'\t' | b'\n' | b'\r') {
            idx += 1;
        }
        idx
    };
    let mut i = skip_ws(0);
    if i >= bytes.len() || bytes[i] != b'{' {
        return Err("expected object".to_string());
    }
    i = skip_ws(i + 1);
    if i < bytes.len() && bytes[i] == b'}' {
        return Err("empty object".to_string());
    }
    let mut id: Option<String> = None;
    let mut query: Option<String> = None;
    loop {
        let (key, next_i) = parse_json_str(line, i)?;
        i = skip_ws(next_i);
        if i >= bytes.len() || bytes[i] != b':' {
            return Err("expected colon".to_string());
        }
        i = skip_ws(i + 1);
        let (val, after_val) = parse_json_str(line, i)?;
        if key == "id" {
            if id.is_some() {
                return Err("duplicate id key".to_string());
            }
            id = Some(val);
        } else if key == "query" {
            if query.is_some() {
                return Err("duplicate query key".to_string());
            }
            query = Some(val);
        } else {
            return Err(format!("unknown key: {key}"));
        }
        i = skip_ws(after_val);
        if i >= bytes.len() {
            return Err("unterminated object".to_string());
        }
        if bytes[i] == b',' {
            i = skip_ws(i + 1);
            if i >= bytes.len() || bytes[i] != b'"' {
                return Err("trailing comma".to_string());
            }
        } else if bytes[i] == b'}' {
            i = skip_ws(i + 1);
            break;
        } else {
            return Err("expected comma or closing brace".to_string());
        }
    }
    if i != bytes.len() {
        return Err("trailing characters after object".to_string());
    }
    match (id, query) {
        (Some(a), Some(b)) => Ok((a, b)),
        _ => Err("missing id or query".to_string()),
    }
}

fn now_secs() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

fn usage() -> &'static str {
    "Usage: rust-baseline --corpus PATH [--frecency PATH] [--now UNIX_SECS] [--mode litecast|tuned|bitmask|bitmask-top8] (--query Q | --queries JSONL_PATH [--iters N])"
}

fn main() {
    let args: Vec<String> = env::args().collect();
    let mut has_corpus = false;
    let mut corpus_path = String::new();
    let mut has_frec = false;
    let mut frec_path = String::new();
    let mut has_queries = false;
    let mut queries_path = String::new();
    let mut has_query = false;
    let mut single_query = String::new();
    let mut has_mode = false;
    let mut mode = "tuned".to_string();
    let mut has_iters = false;
    let mut iters: usize = 50;
    let mut has_now = false;
    let mut now_ts = now_secs();
    let mut i = 1;
    while i < args.len() {
        let next = |idx: usize, flag: &str| -> String {
            if idx + 1 >= args.len() {
                eprintln!("Missing value for {flag}");
                process::exit(2);
            }
            let v = &args[idx + 1];
            if v.starts_with("--") {
                eprintln!("Missing value for {flag} (got flag {v})");
                process::exit(2);
            }
            v.clone()
        };
        match args[i].as_str() {
            "--help" | "-h" => { println!("{}", usage()); return; }
            "--corpus" => {
                if has_corpus { eprintln!("Duplicate --corpus"); process::exit(2); }
                corpus_path = next(i, "--corpus");
                has_corpus = true;
                i += 2;
            }
            "--frecency" => {
                if has_frec { eprintln!("Duplicate --frecency"); process::exit(2); }
                frec_path = next(i, "--frecency");
                has_frec = true;
                i += 2;
            }
            "--queries" => {
                if has_queries { eprintln!("Duplicate --queries"); process::exit(2); }
                queries_path = next(i, "--queries");
                has_queries = true;
                i += 2;
            }
            "--query" => {
                if has_query { eprintln!("Duplicate --query"); process::exit(2); }
                single_query = next(i, "--query");
                has_query = true;
                i += 2;
            }
            arg if arg.starts_with("--query=") => {
                if has_query { eprintln!("Duplicate --query"); process::exit(2); }
                single_query = arg[8..].to_string();
                has_query = true;
                i += 1;
            }
            "--mode" => {
                if has_mode { eprintln!("Duplicate --mode"); process::exit(2); }
                mode = next(i, "--mode");
                if !matches!(mode.as_str(), "litecast" | "tuned" | "bitmask" | "bitmask-top8") {
                    eprintln!("Unknown --mode: {mode}");
                    process::exit(2);
                }
                has_mode = true;
                i += 2;
            }
            "--iters" => {
                if has_iters { eprintln!("Duplicate --iters"); process::exit(2); }
                iters = next(i, "--iters").parse().unwrap_or_else(|_| {
                    eprintln!("Invalid --iters value");
                    process::exit(2);
                });
                if iters == 0 {
                    eprintln!("--iters must be positive");
                    process::exit(2);
                }
                has_iters = true;
                i += 2;
            }
            "--now" => {
                if has_now { eprintln!("Duplicate --now"); process::exit(2); }
                now_ts = next(i, "--now").parse().unwrap_or_else(|_| {
                    eprintln!("Invalid --now value");
                    process::exit(2);
                });
                has_now = true;
                i += 2;
            }
            other => {
                eprintln!("Unknown argument: {other}");
                process::exit(2);
            }
        }
    }
    if !has_corpus || corpus_path.is_empty() {
        eprintln!("{}", usage());
        process::exit(2);
    }
    if has_query && has_queries {
        eprintln!("--query and --queries are mutually exclusive");
        process::exit(2);
    }
    if !has_query && !has_queries {
        eprintln!("Provide --query Q or --queries PATH");
        process::exit(2);
    }
    if has_query && has_iters {
        eprintln!("--iters can only be used with --queries");
        process::exit(2);
    }
    if has_frec && frec_path.is_empty() {
        eprintln!("Empty --frecency path");
        process::exit(2);
    }
    if !matches!(mode.as_str(), "litecast" | "tuned" | "bitmask" | "bitmask-top8") {
        eprintln!("Unknown --mode: {mode}");
        process::exit(2);
    }
    let frec = load_frecency(&frec_path, now_ts).unwrap_or_else(|e| {
        eprintln!("{e}");
        process::exit(2);
    });
    let index = load_corpus(&corpus_path, &frec).unwrap_or_else(|e| {
        eprintln!("{e}");
        process::exit(2);
    });
    let mut matcher = Matcher::new(Config::DEFAULT);
    let mut norm = String::with_capacity(64);
    let mut atoms: Vec<Atom> = Vec::with_capacity(8);
    let mut scored: Vec<Hit> = Vec::with_capacity(256);

    let run_one = |q: &str, matcher: &mut Matcher, norm: &mut String, atoms: &mut Vec<Atom>, scored: &mut Vec<Hit>| {
        match mode.as_str() {
            "litecast" => *scored = query_litecast(&index, q, 8),
            "tuned" => query_engine(&index, q, 8, false, false, false, matcher, norm, atoms, scored),
            "bitmask" => query_engine(&index, q, 8, true, true, false, matcher, norm, atoms, scored),
            "bitmask-top8" => query_engine(&index, q, 8, true, true, true, matcher, norm, atoms, scored),
            _ => unreachable!(),
        }
    };

    if has_query {
        run_one(&single_query, &mut matcher, &mut norm, &mut atoms, &mut scored);
        for h in &scored {
            let e = &index.entries[h.idx];
            println!("{}\t{}\t{}\t{}", h.score, sanitize_tsv(&e.name), sanitize_tsv(&e.target), sanitize_tsv(&e.id));
        }
        return;
    }

    let qraw = fs::read_to_string(&queries_path).unwrap_or_else(|e| {
        eprintln!("Failed to read queries {queries_path}: {e}");
        process::exit(2);
    });
    for line in qraw.lines() {
        if line.is_empty() {
            continue;
        }
        let (qid, q) = parse_jsonl_query(line).unwrap_or_else(|e| {
            eprintln!("Invalid JSONL query line: {e}");
            process::exit(2);
        });
        run_one(&q, &mut matcher, &mut norm, &mut atoms, &mut scored);
        run_one(&q, &mut matcher, &mut norm, &mut atoms, &mut scored);
        let t0 = Instant::now();
        for _ in 0..iters {
            run_one(&q, &mut matcher, &mut norm, &mut atoms, &mut scored);
        }
        let elapsed_ns = t0.elapsed().as_nanos() / (iters as u128);
        let top: Vec<String> = scored
            .iter()
            .map(|h| {
                let e = &index.entries[h.idx];
                format!(
                    "{{\"id\":\"{}\",\"name\":\"{}\",\"score\":{}}}",
                    json_escape(&e.id),
                    json_escape(&e.name),
                    h.score
                )
            })
            .collect();
        println!(
            "{{\"id\":\"{}\",\"query\":\"{}\",\"ns\":{},\"top\":[{}]}}",
            json_escape(&qid),
            json_escape(&q),
            elapsed_ns,
            top.join(",")
        );
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sample_index() -> Index {
        let items = [
            (0u8, "app", "Google Chrome", "/Applications/Google Chrome.app", 400i64),
            (0u8, "app", "LM Studio", "/Applications/LM Studio.app", 0),
            (0u8, "app", "BetterTouchTool", "/Applications/BetterTouchTool.app", 0),
            (2u8, "file", "café-menu-notes.md", "~/Documents/café-menu-notes.md", 0),
            (2u8, "file", "Caféine", "~/Documents/Caféine", 0),
        ];
        let mut masks = Vec::new();
        let mut entries = Vec::new();
        for (kind, ks, name, target, boost) in items {
            masks.push(compute_entry_mask(name));
            entries.push(Entry {
                kind,
                id: make_entry_id(ks, name, target),
                name: name.to_string(),
                name_u32: Utf32String::from(name),
                target: target.to_string(),
                frecency_boost: boost,
                initials: extract_initials(name),
            });
        }
        Index { masks, entries }
    }

    #[test]
    fn frecency_matches_decay_tiers_and_cap() {
        let now = 1_798_145_000u64;
        let day = 86_400u64;
        assert_eq!(frecency_boost(0, now, now), 0);
        assert_eq!(frecency_boost(1, now, now), 161);
        assert_eq!(frecency_boost(1, now - day, now), 121);
        assert_eq!(frecency_boost(1, now - 3 * day, now), 91);
        assert_eq!(frecency_boost(1, now - 7 * day, now), 61);
        assert_eq!(frecency_boost(1, now - 30 * day, now), 41);
        assert_eq!(frecency_boost(120, now, now), 400);
    }

    #[test]
    fn bitmask_matches_unmasked_on_syntax_and_unicode() {
        let index = sample_index();
        let mut m = Matcher::new(Config::DEFAULT);
        let mut norm = String::new();
        let mut atoms = Vec::new();
        let mut unmasked = Vec::new();
        let mut masked = Vec::new();
        let mut bounded = Vec::new();
        for q in ["goo !z", "!z", "^google", "chrome$", "'exact", "Go   Chrome", "café", "lms", "ci"] {
            query_engine(&index, q, 8, false, true, false, &mut m, &mut norm, &mut atoms, &mut unmasked);
            query_engine(&index, q, 8, true, true, false, &mut m, &mut norm, &mut atoms, &mut masked);
            query_engine(&index, q, 8, true, true, true, &mut m, &mut norm, &mut atoms, &mut bounded);
            let u_ids: Vec<(usize, i64)> = unmasked.iter().map(|h| (h.idx, h.score)).collect();
            let m_ids: Vec<(usize, i64)> = masked.iter().map(|h| (h.idx, h.score)).collect();
            let b_ids: Vec<(usize, i64)> = bounded.iter().map(|h| (h.idx, h.score)).collect();
            assert_eq!(u_ids, m_ids, "mask mismatch on query {q:?}");
            assert_eq!(u_ids, b_ids, "top8 mismatch on query {q:?}");
        }
    }

    #[test]
    fn extract_initials_handles_contiguous_capitals_and_unicode() {
        assert_eq!(extract_initials("LM Studio"), b"lms");
        assert_eq!(extract_initials("PDF Expert"), b"pdfe");
        assert_eq!(extract_initials("BetterTouchTool"), b"btt");
        assert_eq!(extract_initials("Caféine"), b"");
    }

    #[test]
    fn json_escape_and_jsonl_roundtrip_control_chars() {
        let s = "a\u{0001}b\tc\"d\\e";
        let line = format!("{{\"id\":\"{}\",\"query\":\"{}\"}}", json_escape(s), json_escape("top\thalf"));
        let (id, q) = parse_jsonl_query(&line).unwrap();
        assert_eq!(id, s);
        assert_eq!(q, "top\thalf");

        let emoji_line = "{\"id\":\"e1\",\"query\":\"hi \\uD83D\\uDE0A\"}";
        let (eid, eq) = parse_jsonl_query(emoji_line).unwrap();
        assert_eq!(eid, "e1");
        assert_eq!(eq, "hi 😊");

        for bad in [
            "{\"id\":\"a\",\"query\":\"x\"}junk",
            "{\"id\":\"a\",\"query\":\"x\",}",
            "{\"id\":\"a\",\"query\":\"x\"",
            "{\"id\":\"a\",\"query\":\"x\",\"query\":\"y\"}",
            "{\"id\":\"a\",\"query\":\"\u{0001}\"}",
            "{\"id\":\"a\",\"query\":\"\\ud800\\u0041\"}",
            "{\"id\":\"a\",\"query\":\"\\u+041\"}",
            "{\"id\":\"a\",\"query\":\"\\udc00\"}",
            "{\"id\":\"a\",\"query\":\"x\",\"extra\":\"z\"}",
        ] {
            assert!(parse_jsonl_query(bad).is_err(), "expected error for {bad:?}");
        }
    }
}
