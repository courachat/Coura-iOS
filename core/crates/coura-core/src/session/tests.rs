// Scenarios taken from COURA's own incidents: one bundle read by many people, setups repeated
// until answered, relays resending everything, two phones setting up at the same time, a contact
// who reinstalled, groups losing a member.

use super::*;
use crate::storage::MemoryStorage;

const NS: &str = "main";
const T0: u64 = 1_765_000_000_000;

struct Phone {
    name: &'static str,
    kv: MemoryStorage,
}

impl Phone {
    fn new(name: &'static str) -> Self {
        let p = Phone { name, kv: MemoryStorage::new() };
        init_keys(&p.kv, NS, T0).unwrap();
        p
    }
    fn bundle(&self) -> LsBundle {
        bundle(&self.kv, NS).unwrap()
    }
    fn send(&self, to: &Phone, text: &str) -> LsCiphertext {
        encrypt(&self.kv, NS, self.name, to.name, Some(&to.bundle()), text.as_bytes(), T0).unwrap()
    }
    fn send_at(&self, to: &Phone, text: &str, now: u64) -> LsCiphertext {
        encrypt(&self.kv, NS, self.name, to.name, Some(&to.bundle()), text.as_bytes(), now).unwrap()
    }
    fn read(&self, from: &Phone, c: &LsCiphertext) -> SessionResult<String> {
        decrypt(&self.kv, NS, self.name, from.name, c.prekey, &c.body).map(|b| String::from_utf8(b).unwrap())
    }
}

fn session_version(p: &Phone, peer: &str) -> u32 {
    let store = LsStore::new(&p.kv, NS);
    block_on(store.load_session(&address(peer))).unwrap().unwrap().session_version().unwrap()
}

#[test]
fn post_quantum_session_both_ways() {
    let a = Phone::new("alice");
    let b = Phone::new("bob");
    verify_bundle(&b.bundle()).unwrap();
    let m1 = a.send(&b, "hello");
    assert!(m1.prekey);
    assert_eq!(b.read(&a, &m1).unwrap(), "hello");
    assert_eq!(session_version(&b, "alice"), 4, "PQXDH session");
    let r1 = b.send(&a, "hi");
    assert!(!r1.prekey, "bob answers on the session alice set up");
    assert_eq!(a.read(&b, &r1).unwrap(), "hi");
    let m2 = a.send(&b, "after the answer");
    assert!(!m2.prekey, "setup no longer repeated once answered");
    assert_eq!(b.read(&a, &m2).unwrap(), "after the answer");
}

#[test]
fn twenty_people_use_the_same_published_bundle() {
    let b = Phone::new("bob");
    let names: Vec<&'static str> = (0..20).map(|i| &*Box::leak(format!("p{i}").into_boxed_str())).collect();
    let bundle = b.bundle();
    for n in names {
        let p = Phone::new(n);
        let c = encrypt(&p.kv, NS, n, "bob", Some(&bundle), b"hi bob", T0).unwrap();
        assert_eq!(b.read(&p, &c).unwrap(), "hi bob", "{n}");
        let r = b.send(&p, "hi");
        assert_eq!(p.read(&b, &r).unwrap(), "hi");
    }
}

#[test]
fn setup_repeated_until_answered_any_order() {
    let a = Phone::new("alice");
    let b = Phone::new("bob");
    let m: Vec<LsCiphertext> = (0..3).map(|i| a.send(&b, &format!("m{i}"))).collect();
    assert!(m.iter().all(|c| c.prekey));
    // The third one arrives first and sets the session up; the others follow.
    assert_eq!(b.read(&a, &m[2]).unwrap(), "m2");
    assert_eq!(b.read(&a, &m[0]).unwrap(), "m0");
    assert_eq!(b.read(&a, &m[1]).unwrap(), "m1");
}

#[test]
fn out_of_order_and_lost_messages() {
    let a = Phone::new("alice");
    let b = Phone::new("bob");
    let first = a.send(&b, "first");
    b.read(&a, &first).unwrap();
    let r = b.send(&a, "ok");
    a.read(&b, &r).unwrap();
    let msgs: Vec<LsCiphertext> = (0..50).map(|i| a.send(&b, &format!("n{i}"))).collect();
    // Every third lost, the rest backwards.
    for (i, c) in msgs.iter().enumerate().rev() {
        if i % 3 == 0 { continue; }
        assert_eq!(b.read(&a, c).unwrap(), format!("n{i}"));
    }
    let late = &msgs[0];
    assert_eq!(b.read(&a, late).unwrap(), "n0", "a lost message delivered much later");
}

#[test]
fn relay_resends_everything_at_startup() {
    let a = Phone::new("alice");
    let b = Phone::new("bob");
    let mut sent = Vec::new();
    for i in 0..10 {
        let c = a.send(&b, &format!("a{i}"));
        b.read(&a, &c).unwrap();
        sent.push(c);
        let r = b.send(&a, &format!("b{i}"));
        a.read(&b, &r).unwrap();
    }
    // Every copy is refused. Recent ones as Duplicate; once their receiving chain is gone, an old
    // copy only fails to decrypt: the app recognizes copies before decrypting (read marks), the
    // point here is that no copy damages the session.
    for c in &sent {
        assert!(b.read(&a, c).is_err());
    }
    let last = sent.last().unwrap();
    assert!(matches!(b.read(&a, last).unwrap_err(), SessionError::Duplicate));
    // The session survived the replay storm.
    let c = a.send(&b, "still fine");
    assert_eq!(b.read(&a, &c).unwrap(), "still fine");
    let r = b.send(&a, "yes");
    assert_eq!(a.read(&b, &r).unwrap(), "yes");
}

#[test]
fn old_setup_redelivered_after_reset_does_not_break_the_new_session() {
    let a = Phone::new("alice");
    let b = Phone::new("bob");
    let old = a.send(&b, "old setup");
    b.read(&a, &old).unwrap();
    let r = b.send(&a, "ok");
    a.read(&b, &r).unwrap();
    // Alice resets (stuck-message retry) and sets up a new session.
    reset_session(&a.kv, NS, "bob").unwrap();
    let new = a.send(&b, "new setup");
    assert!(new.prekey);
    assert_eq!(b.read(&a, &new).unwrap(), "new setup");
    // A relay hands the old setup out again.
    assert!(b.read(&a, &old).is_err());
    // Both directions still work.
    let r2 = b.send(&a, "on the new one");
    assert_eq!(a.read(&b, &r2).unwrap(), "on the new one");
    let n2 = a.send(&b, "and back");
    assert_eq!(b.read(&a, &n2).unwrap(), "and back");
}

#[test]
fn unread_old_session_message_arriving_late() {
    // The risk: libsignal can bring an archived session back when a late, never-read message of it
    // decrypts. The conversation must keep working both ways afterwards.
    let a = Phone::new("alice");
    let b = Phone::new("bob");
    let s1 = a.send(&b, "s1");
    b.read(&a, &s1).unwrap();
    let r = b.send(&a, "ok");
    a.read(&b, &r).unwrap();
    let late = a.send(&b, "late on session 1");
    reset_session(&a.kv, NS, "bob").unwrap();
    let s2 = a.send(&b, "s2");
    assert_eq!(b.read(&a, &s2).unwrap(), "s2");
    let r2 = b.send(&a, "ok2");
    a.read(&b, &r2).unwrap();
    assert_eq!(b.read(&a, &late).unwrap(), "late on session 1");
    for i in 0..3 {
        let x = b.send(&a, &format!("b{i}"));
        assert_eq!(a.read(&b, &x).unwrap(), format!("b{i}"));
        let y = a.send(&b, &format!("a{i}"));
        assert_eq!(b.read(&a, &y).unwrap(), format!("a{i}"));
    }
}

#[test]
fn both_set_up_at_the_same_time() {
    let a = Phone::new("alice");
    let b = Phone::new("bob");
    let from_a = a.send(&b, "from alice");
    let from_b = b.send(&a, "from bob");
    assert_eq!(b.read(&a, &from_a).unwrap(), "from alice");
    assert_eq!(a.read(&b, &from_b).unwrap(), "from bob");
    for i in 0..5 {
        let x = a.send(&b, &format!("a{i}"));
        assert_eq!(b.read(&a, &x).unwrap(), format!("a{i}"));
        let y = b.send(&a, &format!("b{i}"));
        assert_eq!(a.read(&b, &y).unwrap(), format!("b{i}"));
    }
}

#[test]
fn contact_reinstalled_with_a_new_identity() {
    let a = Phone::new("alice");
    let b_old = Phone::new("bob");
    let m = a.send(&b_old, "hi");
    b_old.read(&a, &m).unwrap();
    let r = b_old.send(&a, "hi");
    a.read(&b_old, &r).unwrap();
    let old_key = peer_identity(&a.kv, NS, "bob").unwrap().unwrap();

    let b = Phone::new("bob"); // reinstalled: everything new
    let lost = a.send(&b, "to the old bob");
    assert!(b.read(&a, &lost).is_err(), "the new phone cannot read the old session");
    // The app resets and sets up again from the new bundle.
    reset_session(&a.kv, NS, "bob").unwrap();
    let again = a.send(&b, "again");
    assert_eq!(b.read(&a, &again).unwrap(), "again");
    let new_key = peer_identity(&a.kv, NS, "bob").unwrap().unwrap();
    assert_ne!(old_key, new_key, "the identity change is visible (safety number changes)");
    let r2 = b.send(&a, "back");
    assert_eq!(a.read(&b, &r2).unwrap(), "back");
}

#[test]
fn unanswered_setup_expires_after_30_days() {
    let a = Phone::new("alice");
    let b = Phone::new("bob");
    let _ = a.send(&b, "never delivered");
    let later = T0 + 31 * 24 * 3600 * 1000;
    let e = encrypt(&a.kv, NS, "alice", "bob", None, b"x", later).map(|_| ()).unwrap_err();
    assert!(matches!(e, SessionError::NoSession), "{e:?}");
    let c = a.send_at(&b, "fresh setup", later);
    assert!(c.prekey);
    assert_eq!(b.read(&a, &c).unwrap(), "fresh setup");
}

#[test]
fn replayed_setup_cannot_recreate_a_forgotten_session() {
    let a = Phone::new("alice");
    let b = Phone::new("bob");
    let m = a.send(&b, "hello");
    b.read(&a, &m).unwrap();
    forget_peer(&b.kv, NS, "alice").unwrap();
    let e = b.read(&a, &m).unwrap_err();
    assert!(matches!(e, SessionError::StaleSetup), "{e:?}");
}

#[test]
fn safety_number_is_the_same_on_both_phones() {
    let a = Phone::new("alice");
    let b = Phone::new("bob");
    let m = a.send(&b, "x");
    b.read(&a, &m).unwrap();
    let ka = identity_public(&a.kv, NS).unwrap();
    let kb = identity_public(&b.kv, NS).unwrap();
    let on_a = safety_number("alice", &ka, "bob", &peer_identity(&a.kv, NS, "bob").unwrap().unwrap()).unwrap();
    let on_b = safety_number("bob", &kb, "alice", &peer_identity(&b.kv, NS, "alice").unwrap().unwrap()).unwrap();
    assert_eq!(on_a, on_b);
    assert_eq!(on_a.len(), 60);
}

#[test]
fn namespaces_are_separate() {
    let kv = MemoryStorage::new();
    init_keys(&kv, "main", T0).unwrap();
    init_keys(&kv, "link1", T0).unwrap();
    assert_ne!(identity_public(&kv, "main").unwrap(), identity_public(&kv, "link1").unwrap());
}

#[test]
fn group_with_a_member_leaving() {
    let a = Phone::new("alice");
    let b = Phone::new("bob");
    let c = Phone::new("carol");
    let g = "group-1";
    let skdm = group_distribution(&a.kv, NS, "alice", g).unwrap();
    group_process_distribution(&b.kv, NS, g, "alice", &skdm).unwrap();
    group_process_distribution(&c.kv, NS, g, "alice", &skdm).unwrap();
    for i in 0..5 {
        let m = group_encrypt(&a.kv, NS, "alice", g, format!("g{i}").as_bytes()).unwrap();
        assert_eq!(group_decrypt(&b.kv, NS, g, "alice", &m).unwrap(), format!("g{i}").as_bytes());
        assert_eq!(group_decrypt(&c.kv, NS, g, "alice", &m).unwrap(), format!("g{i}").as_bytes());
    }
    // A message read twice (relay resend).
    let m = group_encrypt(&a.kv, NS, "alice", g, b"once").unwrap();
    group_decrypt(&b.kv, NS, g, "alice", &m).unwrap();
    assert!(matches!(group_decrypt(&b.kv, NS, g, "alice", &m).unwrap_err(), SessionError::Duplicate));
    // Carol leaves: new sender key, sent to Bob only.
    let skdm2 = group_rotate(&a.kv, NS, "alice", g).unwrap();
    group_process_distribution(&b.kv, NS, g, "alice", &skdm2).unwrap();
    let after = group_encrypt(&a.kv, NS, "alice", g, b"carol left").unwrap();
    assert_eq!(group_decrypt(&b.kv, NS, g, "alice", &after).unwrap(), b"carol left");
    assert!(matches!(group_decrypt(&c.kv, NS, g, "alice", &after).unwrap_err(), SessionError::NoSenderKey));
    // Same distribution message received twice: harmless.
    group_process_distribution(&b.kv, NS, g, "alice", &skdm2).unwrap();
    let again = group_encrypt(&a.kv, NS, "alice", g, b"still").unwrap();
    assert_eq!(group_decrypt(&b.kv, NS, g, "alice", &again).unwrap(), b"still");
}

#[test]
fn new_member_receives_every_sender_key() {
    // The old bug: a new member could only talk to the admin. Here every member sends their
    // distribution to the newcomer, and the newcomer's reaches everyone.
    let members = [Phone::new("admin"), Phone::new("m1"), Phone::new("m2")];
    let newcomer = Phone::new("new");
    let g = "group-2";
    for m in &members {
        let d = group_distribution(&m.kv, NS, m.name, g).unwrap();
        group_process_distribution(&newcomer.kv, NS, g, m.name, &d).unwrap();
    }
    let dn = group_distribution(&newcomer.kv, NS, "new", g).unwrap();
    for m in &members {
        group_process_distribution(&m.kv, NS, g, "new", &dn).unwrap();
    }
    let hello = group_encrypt(&newcomer.kv, NS, "new", g, b"hello all").unwrap();
    for m in &members {
        assert_eq!(group_decrypt(&m.kv, NS, g, "new", &hello).unwrap(), b"hello all");
        let back = group_encrypt(&m.kv, NS, m.name, g, b"welcome").unwrap();
        assert_eq!(group_decrypt(&newcomer.kv, NS, g, m.name, &back).unwrap(), b"welcome");
    }
}

#[test]
fn a_group_message_cannot_be_moved_to_another_group() {
    let a = Phone::new("alice");
    let b = Phone::new("bob");
    let d1 = group_distribution(&a.kv, NS, "alice", "g1").unwrap();
    let d2 = group_distribution(&a.kv, NS, "alice", "g2").unwrap();
    group_process_distribution(&b.kv, NS, "g1", "alice", &d1).unwrap();
    group_process_distribution(&b.kv, NS, "g2", "alice", &d2).unwrap();
    let m = group_encrypt(&a.kv, NS, "alice", "g1", b"for g1").unwrap();
    assert!(matches!(group_decrypt(&b.kv, NS, "g2", "alice", &m).unwrap_err(), SessionError::NoSenderKey));
    assert_eq!(group_decrypt(&b.kv, NS, "g1", "alice", &m).unwrap(), b"for g1");
    assert!(group_has_sender(&b.kv, NS, "g1", "alice").unwrap());
    assert!(!group_has_sender(&b.kv, NS, "g3", "alice").unwrap());
}

#[test]
fn late_message_of_the_previous_sender_key_still_reads() {
    let a = Phone::new("alice");
    let b = Phone::new("bob");
    let g = "g";
    let d1 = group_distribution(&a.kv, NS, "alice", g).unwrap();
    group_process_distribution(&b.kv, NS, g, "alice", &d1).unwrap();
    let late = group_encrypt(&a.kv, NS, "alice", g, b"before rotation").unwrap();
    let d2 = group_rotate(&a.kv, NS, "alice", g).unwrap();
    group_process_distribution(&b.kv, NS, g, "alice", &d2).unwrap();
    let now = group_encrypt(&a.kv, NS, "alice", g, b"after").unwrap();
    assert_eq!(group_decrypt(&b.kv, NS, g, "alice", &now).unwrap(), b"after");
    assert_eq!(group_decrypt(&b.kv, NS, g, "alice", &late).unwrap(), b"before rotation");
}

#[test]
fn forgetting_a_group_erases_its_sender_keys() {
    let a = Phone::new("alice");
    let b = Phone::new("bob");
    let g = "group-3";
    let other = "group-4";
    let skdm = group_distribution(&a.kv, NS, "alice", g).unwrap();
    group_process_distribution(&b.kv, NS, g, "alice", &skdm).unwrap();
    let skdm_other = group_distribution(&a.kv, NS, "alice", other).unwrap();
    group_process_distribution(&b.kv, NS, other, "alice", &skdm_other).unwrap();
    let m = group_encrypt(&a.kv, NS, "alice", g, b"before").unwrap();

    // Bob drops Alice's key for g only: g becomes unreadable, the other group is untouched.
    group_forget_senders(&b.kv, NS, g, &["alice".to_string()]).unwrap();
    assert!(!group_has_sender(&b.kv, NS, g, "alice").unwrap());
    assert!(matches!(group_decrypt(&b.kv, NS, g, "alice", &m).unwrap_err(), SessionError::NoSenderKey));
    let o = group_encrypt(&a.kv, NS, "alice", other, b"other").unwrap();
    assert_eq!(group_decrypt(&b.kv, NS, other, "alice", &o).unwrap(), b"other");

    // Alice forgets g entirely: her own key for it is gone, the other group still works.
    group_forget(&a.kv, NS, "alice", g, &["bob".to_string()]).unwrap();
    assert!(matches!(group_encrypt(&a.kv, NS, "alice", g, b"x").unwrap_err(), SessionError::NoSenderKey));
    let dist_g = SenderKeyDistributionMessage::try_from(skdm.as_slice()).unwrap().distribution_id().unwrap();
    let store = LsStore::new(&a.kv, NS);
    assert!(store.get(sender_key_key(&store, "alice", dist_g), "test").unwrap().is_none());
    assert!(group_encrypt(&a.kv, NS, "alice", other, b"y").is_ok());
}
