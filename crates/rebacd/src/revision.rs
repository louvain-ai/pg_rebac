//! Comparing SpiceDB revisions, read from ZedTokens, so the Watch loop can tell when a resumed stream has delivered
//! everything up to a revision read at the head (`SpiceDb::head_revision`).
//!
//! A ZedToken is base64 of a `DecodedZedToken` protobuf whose `v1` (field 3) holds the datastore's revision string
//! (field 1). Within one datastore revisions are ordered, and their strings take one of two shapes:
//!
//! - a DECIMAL (`1795557137917555507`, or `1795557137917555507.0000000001`): the in-memory datastore, and the shape
//!   MySQL, CockroachDB and Spanner write. Ordered as numbers.
//! - base64 of a Postgres snapshot (`impl.v1.PostgresRevision`: `xmin` field 1, `relative_xmax` field 2, the
//!   in-progress list `relative_xips` field 3, each relative to xmin): the Postgres datastore. Snapshots are only partly
//!   ordered. S covers H when H knows the outcome of no transaction S does not: none of S's in-progress transactions
//!   is settled in H, and every transaction in `[S.xmax, H.xmax)` is in progress in H. That is SpiceDB's own comparison
//!   (`pgSnapshot.otherHasMoreInfo`, `internal/datastore/postgres/snapshot.go`), so two revisions SpiceDB orders are
//!   ordered here, and two it calls concurrent are neither covering the other.
//!
//! Anything else is incomparable, and the caller must not treat the stream as caught up on a guess.

use base64::{engine::general_purpose::STANDARD, Engine};
use std::cmp::Ordering;

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Revision {
    /// The integer part and the fractional digits (trailing zeros removed), both without leading signs.
    Decimal(String, String),
    /// A Postgres snapshot: its bounds and its in-progress transactions, sorted.
    Snapshot {
        xmin: u64,
        xmax: u64,
        xips: Vec<u64>,
    },
}

/// The revision a ZedToken names, or None for a token this module cannot read.
#[must_use]
pub fn of_token(token: &str) -> Option<Revision> {
    let bytes = STANDARD.decode(token.trim()).ok()?;
    let v1 = field_bytes(&bytes, 3)?;
    let rev = std::str::from_utf8(field_bytes(v1, 1)?).ok()?;
    parse(rev)
}

/// A datastore revision string.
#[must_use]
pub fn parse(rev: &str) -> Option<Revision> {
    let (int, frac) = rev.split_once('.').unwrap_or((rev, ""));
    if !int.is_empty()
        && int.bytes().all(|b| b.is_ascii_digit())
        && frac.bytes().all(|b| b.is_ascii_digit())
    {
        let int = int.trim_start_matches('0');
        let frac = frac.trim_end_matches('0');
        return Some(Revision::Decimal(int.to_string(), frac.to_string()));
    }
    let snap = STANDARD.decode(rev).ok()?;
    let xmin = field_varint(&snap, 1)?;
    // `relative_xmax` is an int64; a negative one arrives as a varint at or above 2^63, which no snapshot has.
    let rel = field_varint(&snap, 2).unwrap_or(0);
    if i64::try_from(rel).is_err() {
        return None;
    }
    let xmax = xmin.checked_add(rel)?;
    let mut xips = field_varints(&snap, 3)?
        .into_iter()
        .map(|r| {
            i64::try_from(r)
                .ok()
                .and_then(|r| xmin.checked_add_signed(r))
        })
        .collect::<Option<Vec<u64>>>()?;
    xips.sort_unstable();
    xips.dedup();
    Some(Revision::Snapshot { xmin, xmax, xips })
}

/// Whether a stream at `through` has delivered everything up to `head`: Some(true) or Some(false), or None when the
/// two cannot be compared (different shapes, or an unreadable token).
#[must_use]
pub fn covers(through: &Revision, head: &Revision) -> Option<bool> {
    match (through, head) {
        (Revision::Decimal(ti, tf), Revision::Decimal(hi, hf)) => {
            let ord = ti
                .len()
                .cmp(&hi.len())
                .then_with(|| ti.cmp(hi))
                .then_with(|| tf.cmp(hf));
            Some(ord != Ordering::Less)
        }
        (Revision::Snapshot { .. }, Revision::Snapshot { .. }) => Some(!knows_more(through, head)),
        _ => None,
    }
}

/// Whether snapshot `other` knows the outcome of a transaction `s` does not (SpiceDB's `otherHasMoreInfo`).
fn knows_more(s: &Revision, other: &Revision) -> bool {
    let (
        Revision::Snapshot {
            xmax: s_xmax,
            xips: s_xips,
            ..
        },
        Revision::Snapshot {
            xmin: o_xmin,
            xmax: o_xmax,
            xips: o_xips,
        },
    ) = (s, other)
    else {
        return false;
    };
    let settled = |t: u64| t < *o_xmin || (t < *o_xmax && o_xips.binary_search(&t).is_err());
    if s_xips.iter().any(|&t| settled(t)) {
        return true;
    }
    if o_xmax > s_xmax {
        let in_progress = o_xips
            .iter()
            .filter(|&&t| t >= *s_xmax && t < *o_xmax)
            .count() as u64;
        return in_progress < o_xmax - s_xmax;
    }
    false
}

/// The varint at `buf[*pos..]`, advancing `pos` past it.
fn varint(buf: &[u8], pos: &mut usize) -> Option<u64> {
    let mut value = 0u64;
    for shift in (0..64).step_by(7) {
        let byte = *buf.get(*pos)?;
        *pos += 1;
        value |= u64::from(byte & 0x7f) << shift;
        if byte & 0x80 == 0 {
            return Some(value);
        }
    }
    None
}

/// One top-level field's value: a varint (wire type 0) or length-delimited bytes (wire type 2).
enum Value<'a> {
    Varint(u64),
    Bytes(&'a [u8]),
}

/// The first top-level field numbered `want` whose value `pick` accepts, or None (also for a malformed message).
fn field<'a, T>(buf: &'a [u8], want: u64, pick: impl Fn(Value<'a>) -> Option<T>) -> Option<T> {
    let mut pos = 0;
    while pos < buf.len() {
        let key = varint(buf, &mut pos)?;
        let value = match key & 7 {
            0 => Value::Varint(varint(buf, &mut pos)?),
            1 => {
                pos = pos.checked_add(8)?;
                continue;
            }
            2 => {
                let len = usize::try_from(varint(buf, &mut pos)?).ok()?;
                let end = pos.checked_add(len)?;
                let bytes = buf.get(pos..end)?;
                pos = end;
                Value::Bytes(bytes)
            }
            5 => {
                pos = pos.checked_add(4)?;
                continue;
            }
            _ => return None,
        };
        if key >> 3 == want {
            if let Some(found) = pick(value) {
                return Some(found);
            }
        }
    }
    None
}

fn field_bytes(buf: &[u8], want: u64) -> Option<&[u8]> {
    field(buf, want, |v| match v {
        Value::Bytes(bytes) => Some(bytes),
        Value::Varint(_) => None,
    })
}

/// Every varint of a repeated field, packed (one length-delimited run) or not.
/// Every value of a repeated varint field, packed or not; None when the message is malformed (a value cut short, a
/// length past the end, an unknown wire type), so that a damaged token is never read as one with fewer in-progress
/// transactions.
fn field_varints(buf: &[u8], want: u64) -> Option<Vec<u64>> {
    let mut out = vec![];
    let mut pos = 0;
    while pos < buf.len() {
        let key = varint(buf, &mut pos)?;
        match key & 7 {
            0 => {
                let v = varint(buf, &mut pos)?;
                if key >> 3 == want {
                    out.push(v);
                }
            }
            2 => {
                let len = usize::try_from(varint(buf, &mut pos)?).ok()?;
                let end = pos.checked_add(len)?;
                let run = buf.get(pos..end)?;
                if key >> 3 == want {
                    let mut p = 0;
                    while p < run.len() {
                        out.push(varint(run, &mut p)?);
                    }
                }
                pos = end;
            }
            1 => pos = pos.checked_add(8).filter(|&p| p <= buf.len())?,
            5 => pos = pos.checked_add(4).filter(|&p| p <= buf.len())?,
            _ => return None,
        }
    }
    Some(out)
}

fn field_varint(buf: &[u8], want: u64) -> Option<u64> {
    field(buf, want, |v| match v {
        Value::Varint(n) => Some(n),
        Value::Bytes(_) => None,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    // Tokens as SpiceDB v1.56.2 returned them from the in-memory datastore.
    const MEM_A: &str = "Gh8KEzE3OTU1NTcxMzc5MTc1NTU1MDcSCGU2ZGQyYzM2";
    const MEM_B: &str = "Gh8KEzE3OTU1NTcxMzg0NTY5NTYxMTESCGU2ZGQyYzM2";

    /// A ZedToken around a revision string, as SpiceDB encodes one (v1, revision, a schema hash).
    fn tok(rev: &str) -> String {
        let mut v1 = vec![0x0a, u8::try_from(rev.len()).unwrap()];
        v1.extend_from_slice(rev.as_bytes());
        v1.extend_from_slice(&[0x12, 8]);
        v1.extend_from_slice(b"e6238e7f");
        let mut t = vec![0x1a, u8::try_from(v1.len()).unwrap()];
        t.extend_from_slice(&v1);
        STANDARD.encode(t)
    }

    // Revisions the Postgres datastore returned (track_commit_timestamp on): a fully consistent check's checked_at,
    // and two Watch positions after it.
    const PG_HEAD: &str = "COIe"; // xmin 3938
    const PG_THROUGH_OLD: &str = "COEeIOAeKKiU3pDnw8b1GA=="; // xmin 3937, txid 3936
    const PG_THROUGH_NEW: &str = "COIeIOEeKNjIzZznw8b1GA=="; // xmin 3938, txid 3937

    #[test]
    fn a_damaged_snapshot_is_unreadable_not_shorter() {
        let rev = |b: &[u8]| parse(&STANDARD.encode(b));
        // xmin 3938, in-progress transactions packed in field 3 as offsets from xmin.
        assert_eq!(
            rev(&[0x08, 0xe2, 0x1e, 0x1a, 0x02, 0x01, 0x02]),
            Some(Revision::Snapshot {
                xmin: 3938,
                xmax: 3938,
                xips: vec![3939, 3940]
            })
        );
        // The run claims three bytes and has two; a value in it is cut short; a fixed64 field runs past the end.
        assert_eq!(rev(&[0x08, 0xe2, 0x1e, 0x1a, 0x03, 0x01, 0x02]), None);
        assert_eq!(rev(&[0x08, 0xe2, 0x1e, 0x1a, 0x02, 0x01, 0x80]), None);
        assert_eq!(rev(&[0x08, 0xe2, 0x1e, 0x19, 0x01, 0x02]), None);
    }

    #[test]
    fn memory_tokens_order_as_numbers() {
        let a = of_token(MEM_A).unwrap();
        let b = of_token(MEM_B).unwrap();
        assert_eq!(covers(&b, &a), Some(true));
        assert_eq!(covers(&a, &b), Some(false));
        assert_eq!(covers(&a, &a), Some(true));
    }

    #[test]
    fn decimals_compare_by_magnitude_not_text() {
        let p = |s| parse(s).unwrap();
        assert_eq!(covers(&p("10"), &p("9")), Some(true));
        assert_eq!(covers(&p("9"), &p("10")), Some(false));
        assert_eq!(covers(&p("5.0000000002"), &p("5.0000000001")), Some(true));
        assert_eq!(covers(&p("5.1"), &p("5.10")), Some(true));
        assert_eq!(covers(&p("5"), &p("5.0000000001")), Some(false));
        assert_eq!(covers(&p("007"), &p("7")), Some(true));
    }

    #[test]
    fn postgres_snapshots_compare_by_what_each_has_seen_settle() {
        let head = of_token(&tok(PG_HEAD)).unwrap();
        assert_eq!(
            head,
            Revision::Snapshot {
                xmin: 3938,
                xmax: 3938,
                xips: vec![]
            }
        );
        assert_eq!(
            covers(&of_token(&tok(PG_THROUGH_OLD)).unwrap(), &head),
            Some(false)
        );
        assert_eq!(
            covers(&of_token(&tok(PG_THROUGH_NEW)).unwrap(), &head),
            Some(true)
        );
        // A head that has seen 101 to 104 settle, with 100 still in flight, is covered only by a snapshot that has
        // seen them too.
        let busy = Revision::Snapshot {
            xmin: 100,
            xmax: 105,
            xips: vec![100],
        };
        assert_eq!(
            covers(
                &Revision::Snapshot {
                    xmin: 104,
                    xmax: 104,
                    xips: vec![]
                },
                &busy
            ),
            Some(false)
        );
        assert_eq!(
            covers(
                &Revision::Snapshot {
                    xmin: 105,
                    xmax: 105,
                    xips: vec![]
                },
                &busy
            ),
            Some(true)
        );
    }

    /// A transaction left open in SpiceDB's Postgres (939) holds xmin: two consecutive writes still order, by what
    /// each knows, as SpiceDB orders them; two that each settled a transaction the other did not are concurrent.
    #[test]
    fn postgres_snapshots_order_past_an_open_transaction() {
        let snap = |xmax, xips: &[u64]| Revision::Snapshot {
            xmin: 939,
            xmax,
            xips: xips.to_vec(),
        };
        let (first, second) = (snap(944, &[939]), snap(945, &[939]));
        assert_eq!(
            covers(&second, &first),
            Some(true),
            "the later write knows 944"
        );
        assert_eq!(covers(&first, &second), Some(false));
        let (a, b) = (snap(945, &[939, 941]), snap(945, &[939, 942]));
        assert_eq!(
            (covers(&a, &b), covers(&b, &a)),
            (Some(false), Some(false)),
            "concurrent"
        );
        // Read back from bytes: xmin 939, relative_xmax 6, relative_xips [0] packed.
        let rev =
            parse(&STANDARD.encode([0x08, 0xab, 0x07, 0x10, 0x06, 0x1a, 0x01, 0x00])).unwrap();
        assert_eq!(rev, snap(945, &[939]));
        // Duplicate xips are deduplicated so `knows_more` never over-counts in-progress transactions.
        let dup = parse(&STANDARD.encode([0x08, 0xab, 0x07, 0x10, 0x06, 0x1a, 0x02, 0x00, 0x00]))
            .unwrap();
        assert_eq!(dup, snap(945, &[939]));
    }

    #[test]
    fn unreadable_or_mixed_is_incomparable() {
        assert_eq!(of_token("not base64!"), None);
        assert_eq!(of_token(""), None);
        let mem = of_token(MEM_A).unwrap();
        let pg = of_token(&tok(PG_HEAD)).unwrap();
        assert_eq!(covers(&mem, &pg), None);
    }
}
