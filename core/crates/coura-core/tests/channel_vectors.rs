// Channel test vectors (docs/CHANNELS.md §14).
//
// Every expected value below was computed by this crate AND independently by a separate
// JavaScript implementation of the specification (Node crypto + nostr-tools): both agreed on all
// of them. A change here means the wire format changed and existing channels would break.

use coura_core::channels::*;
use coura_core::nostr::event::Event;
use coura_core::platform::SecretKey32;

const CONTENT_KEY: [u8; 32] = [0x11; 32];
const ACCOUNT_SK: [u8; 32] = [0x22; 32];
const CHANNEL_SK: [u8; 32] = [0x33; 32];
const CHANNEL_PK: &str = "3c72addb4fdf09af94f0c94d7fe92a386a7e70cf8a1d85916386bb2535c7b1b1";
const INVITE_PK: &str = "2c0b7cf95324a07d05398b240174dc0c2be444d96b159aa6c7f7b1e668680991";

fn h32(s: &str) -> [u8; 32] {
    hex::decode(s).unwrap().try_into().unwrap()
}

#[test]
fn content_key_derivations() {
    let ck = SecretKey32(CONTENT_KEY);
    let tag = tag_key(&ck);
    assert_eq!(hex::encode(enc_key(&ck).as_bytes()), "095f12839dde9a16344cf8cd228fb5dc89c22619370c0bca36e6c7188856c8b4");
    assert_eq!(hex::encode(tag.as_bytes()), "df6e46ed738f1fd9a6854a827dabb06475c0e2baf76237d05435b64a044a6d55");
    assert_eq!(channel_tag(&tag, 100), "daeb77ca17945a5516f6b17964d2c9015209ab4c99566a68e5edabb3c4b34864");
    assert_eq!(comment_tag(&tag, &[0x55; 32]), "90da10a87d73f9d36963da280f40a9eace59b136e01f7fac164c4af9a7cbdb93");
}

#[test]
fn member_derivations() {
    let member = member_keypair(&ACCOUNT_SK, &h32(CHANNEL_PK)).unwrap();
    assert_eq!(hex::encode(member.public), "23544103b1b85ed9b5628820e9cfd4cd48932230e5ccddb78acc375feb08cf25");
    let conv = member_conv(&CHANNEL_SK, &member.public).unwrap();
    assert_eq!(hex::encode(conv.as_bytes()), "abbad68bded79a0732fe250f2fe241983caf295cfa5eb6e76b3f6817d3bc96d8");
    assert_eq!(member_conv(&member.secret, &h32(CHANNEL_PK)).unwrap().as_bytes(), conv.as_bytes());
    assert_eq!(member_tag(&conv, 7), "4f6873e2476a4c6596351000483972b7f84fdfeaf81d71403419ff8165e1f4d0");
}

#[test]
fn link_derivations_and_encoding() {
    let invite_pk = h32(INVITE_PK);
    assert_eq!(join_tag(&invite_pk), "810f0d72b9a57a3b04b95c8c16adaf9b5dbc7af7355f3db4eb489d0424d00d47");
    assert_eq!(hex::encode(link_key(&invite_pk).as_bytes()), "887eec699c66f9269744409394537f95a5d751d9584003e4c4be430f643d2e5a");
    let link = ChannelLink {
        channel_pk: h32(CHANNEL_PK),
        invite_pk,
        expires_at: 0,
        name: "Élan".into(),
        wake_id: vec![],
        relays: vec!["wss://nos.lol".into()],
    };
    let token = "ATxyrdtP3wmvlPDJTX_pKjhqfnDPih2FkWOGuyU1x7GxLAt8-VMkoH0FOYskAXTcDCvkRNlrFZqmx_ex5mhoCZEAAAAAAAAAAAXDiWxhbgB3c3M6Ly9ub3MubG9s";
    assert_eq!(link.to_token().unwrap(), token);
    assert_eq!(ChannelLink::parse(token).unwrap(), link);
}

#[test]
fn backup_and_fingerprint() {
    assert_eq!(hex::encode(backup_key(&ACCOUNT_SK).as_bytes()), "56c205f532cc1d7a4f20d00a1ebfe7367ea10ed5c4a9e7cce529fee16661801a");
    assert_eq!(backup_d(&ACCOUNT_SK, 1), "d9cb45550ec8241c871882c16c65c81591124adadc9020b543d3b49d5b008fc7");
    assert_eq!(fingerprint(&h32(CHANNEL_PK)), "93377 71585 89696 75045 35817 35032");
}

// A post wrapped by this crate (random nonce), checked to decrypt and verify in the JS
// implementation too.
#[test]
fn fixed_outer_event_unwraps() {
    let outer: Event = serde_json::from_str(r#"{"content":"AitfxseVzR1Yq0QO6P5UwoP6K9i2NBJgrExRFiQIyVYeLDc2lJcRnqHE/dFAj5OOM93uyXiaK9O83GeuI81sHnL4OrR0Hi1OiyO0Lqk6uAvhdnnGwQYp+lCyrWukR82TcikLFpTP1g054PtX3KgJ9mY8oB2ptwYz1A5H3T87xfAcFK/0oVAGXM+n5gPKYfnPD8m3mTotDf8N0KWF860nyd2ZPRHB7F0JHTN1CfLNonYQr0T3qvE9EVp2t6B3oSZT6/K3dFqp2kWXY6EsCFr0IwTHVlmMY21UF2KLTQngu+S11YItx5cs1v5n6nK4FVfvCF/3YZ8Il6yh34vZgGk1IeCVtkCXLBGRkpJhlrBCSViO0QQs5UofCTl4uy6Hozum5LnV9aY3O2QawhHlh1ROVWe3xQ2Nz6kCF9vE8qHQxwlEOTPNYp+QVsrESQLVZV7kldbh/DTuF2r+yE1BLcnyC/YlJtYFNVyIZUvAsd9nSKFI7zBfm2CSRS2Nxzvsx1PTK7yTkhPRwudw43dumP+YcrWSD2+2o3G4e5LZawNPNYwB9SazGBJp1wb+RB/glPdaST7BS91Wp70YD1buRI+PHZXyqbUP73cO155wlmeZjpGuDQNbTWqfT5ay4N/meBf2jJQivrqurUbb8YELLrFjILtw2L1v+hsjFrSis29D9sUxw6E=","created_at":1790000001,"id":"a7e23d82b6dbb316b1db14ecbd5cb12293f6941f7066e23b0d07ddaf911bfa9e","kind":1059,"pubkey":"4115006305a9c1e0f3f35d54158a7e8ce379665271c678a95c12efa9cc6b8ee4","sig":"7cc760dd4dc4a3d809a11f78ff6c28f73a433a05cd1d5c5799c7f4ae4fb10f78200cc76a023347495eeb781e0e576cbc3074bafb290e725faa3f6acd78a9c5c3","tags":[["h","aeed91e2326a6765ab84647842ffe7b09149fa145b528e9b59a8e2c4ccf5c02b"],["expiration","1821536001"]]}"#).unwrap();
    let ck = SecretKey32(CONTENT_KEY);
    assert_eq!(outer.tags[0][1], channel_tag(&tag_key(&ck), epoch_of(outer.created_at)));
    let inner = unwrap(&outer, &enc_key(&ck)).unwrap();
    assert_eq!(inner.pubkey, CHANNEL_PK);
    assert_eq!(inner.kind, KIND_ITEM);
    assert_eq!(inner.content, r#"{"t":"post","text":"Élan 😀"}"#);
    let outer_kp = outer_keypair(&CHANNEL_SK, &h32(&inner.id)).unwrap();
    assert_eq!(hex::encode(outer_kp.public), outer.pubkey);
    assert_eq!(hex::encode(&outer_kp.secret[..]), "c9416b12f7695511a1ffb4a59e3775673a78b1d4e59903c4511fbedb7ec60923");
}
