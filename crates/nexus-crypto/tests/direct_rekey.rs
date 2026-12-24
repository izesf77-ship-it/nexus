use nexus_crypto::{Client, Error, Processed};
const GROUP:&[u8]=b"01J8Z9K3M4N5P6Q7R8S9T0V1W4";
const OTHER_GROUP:&[u8]=b"01J8Z9K3M4N5P6Q7R8S9T0V1W5";
const OLD_PEER:&[u8]=b"01J8Z9K3M4N5P6Q7R8S9T0V1W7";
const NEW_PEER:&[u8]=b"01J8Z9K3M4N5P6Q7R8S9T0V1W8";
const LOCAL:&[u8]=b"01J8Z9K3M4N5P6Q7R8S9T0V1W9";
const THIRD:&[u8]=b"01J8Z9K3M4N5P6Q7R8S9T0V1WA";
const EVENT1:&[u8]=b"01J8Z9K3M4N5P6Q7R8S9T0V1WB";
const EVENT2:&[u8]=b"01J8Z9K3M4N5P6Q7R8S9T0V1WC";
const KEY:&[u8]=&[17u8;32];

fn original(b:&mut Client)->Client {
    let mut a=Client::new(OLD_PEER).unwrap();
    a.create_group(GROUP).unwrap();
    let bundle=a.add_member(GROUP,&b.key_package().unwrap()).unwrap();
    b.join_group_checked(GROUP,&bundle.welcome,OLD_PEER,&[OLD_PEER.to_vec(),LOCAL.to_vec()]).unwrap();
    a
}
fn member_ids(b:&mut Client)->Vec<Vec<u8>> {
    let mut m:Vec<_>=b.members(GROUP).unwrap().into_iter().map(|m|m.identity).collect();
    m.sort();m
}
fn fresh(kp:&[u8],gid:&[u8])->(Client,nexus_crypto::AddMemberOutput){
    let mut a=Client::new(NEW_PEER).unwrap();a.create_group(gid).unwrap();
    let reset=a.add_member(gid,kp).unwrap();(a,reset)
}
#[test]
fn actual_persistent_peer_reset_exact_receipt_duplicate_after_restart_without_consuming_again(){
    let dir=tempfile::tempdir().unwrap();let path=dir.path().join("mls.bin");
    let mut b=Client::create(LOCAL,&path,KEY).unwrap();let mut old=original(&mut b);
    let stale=old.encrypt(GROUP,b"old epoch secret").unwrap();
    let kp=b.key_package().unwrap();let (mut peer,reset)=fresh(&kp,GROUP);
    let receipt=b.replace_direct_group_checked(GROUP,3,EVENT1,NEW_PEER,&reset.welcome,&reset.commit).unwrap();
    assert!(!receipt.duplicate);assert_eq!(receipt.seq,3);
    assert_eq!(member_ids(&mut b),vec![NEW_PEER.to_vec(),LOCAL.to_vec()]);
    drop(b);
    let mut b=Client::open(LOCAL,&path,KEY).unwrap();
    let dup=b.replace_direct_group_checked(GROUP,3,EVENT1,NEW_PEER,&reset.welcome,&reset.commit).unwrap();
    assert!(dup.duplicate);assert_eq!(receipt.digest,dup.digest);assert_eq!(receipt.epoch,dup.epoch);
    assert!(b.process_from(GROUP,&stale,OLD_PEER).is_err());
    let new=peer.encrypt(GROUP,b"new iOS epoch").unwrap();
    assert_eq!(b.process_from(GROUP,&new,NEW_PEER).unwrap(),Processed::Application(b"new iOS epoch".to_vec()));
    let response=b.encrypt(GROUP,b"new Desktop reply").unwrap();
    assert_eq!(peer.process_from(GROUP,&response,LOCAL).unwrap(),Processed::Application(b"new Desktop reply".to_vec()));
    assert!(matches!(b.replace_direct_group_checked(GROUP,2,EVENT1,NEW_PEER,&reset.welcome,&reset.commit),Err(Error::DirectResetConflict)));
    assert!(matches!(b.replace_direct_group_checked(GROUP,3,EVENT2,NEW_PEER,&reset.welcome,&reset.commit),Err(Error::DirectResetConflict)));
    let mut different=reset.commit.clone();different[0]^=1;
    assert!(matches!(b.replace_direct_group_checked(GROUP,3,EVENT1,NEW_PEER,&reset.welcome,&different),Err(Error::DirectResetConflict)));
    // A subsequently advanced group cannot be treated as the original reset.
    b.self_update(GROUP).unwrap();
    assert!(matches!(b.replace_direct_group_checked(GROUP,3,EVENT1,NEW_PEER,&reset.welcome,&reset.commit),Err(Error::DirectResetConflict)));
}

#[test]
fn strict_group_signer_roster_rejections_rollback_old_group_and_restore_consumed_keypackage(){
    let dir=tempfile::tempdir().unwrap();let path=dir.path().join("mls.bin");
    let mut b=Client::create(LOCAL,&path,KEY).unwrap();let mut old=original(&mut b);
    let old_members=member_ids(&mut b);let old_epoch=b.epoch(GROUP).unwrap();let kp=b.key_package().unwrap();
    let (_,wrong_group)=fresh(&kp,OTHER_GROUP);
    assert!(matches!(b.replace_direct_group_checked(GROUP,3,EVENT1,NEW_PEER,&wrong_group.welcome,&wrong_group.commit),Err(Error::GroupMismatch)));
    let (_,valid)=fresh(&kp,GROUP);
    assert!(matches!(b.replace_direct_group_checked(GROUP,3,EVENT1,NEW_PEER,&valid.welcome,b"malformed commit"),Err(Error::DirectResetConflict)));
    assert!(matches!(b.replace_direct_group_checked(GROUP,3,EVENT1,NEW_PEER,&valid.welcome,&wrong_group.commit),Err(Error::GroupMismatch)));
    assert!(matches!(b.replace_direct_group_checked(GROUP,3,EVENT1,OLD_PEER,&valid.welcome,&valid.commit),Err(Error::SenderMismatch)));
    let mut third=Client::new(THIRD).unwrap();let mut with_third=Client::new(NEW_PEER).unwrap();
    with_third.create_group(GROUP).unwrap();
    with_third.add_member(GROUP,&third.key_package().unwrap()).unwrap();
    let improper=with_third.add_member(GROUP,&kp).unwrap();
    assert!(matches!(b.replace_direct_group_checked(GROUP,3,EVENT1,NEW_PEER,&improper.welcome,&improper.commit),Err(Error::WelcomeRosterMismatch)));
    assert_eq!(member_ids(&mut b),old_members);assert_eq!(b.epoch(GROUP).unwrap(),old_epoch);
    let old_msg=old.encrypt(GROUP,b"unchanged").unwrap();assert_eq!(b.process_from(GROUP,&old_msg,OLD_PEER).unwrap(),Processed::Application(b"unchanged".to_vec()));
    drop(b);let mut b=Client::open(LOCAL,&path,KEY).unwrap();
    let ok=b.replace_direct_group_checked(GROUP,3,EVENT1,NEW_PEER,&valid.welcome,&valid.commit).unwrap();assert!(!ok.duplicate);
    assert_eq!(member_ids(&mut b),vec![NEW_PEER.to_vec(),LOCAL.to_vec()]);
}

#[cfg(feature="test-faults")]
#[test]
fn injected_atomic_commit_failure_preserves_old_group_and_does_not_write_receipt(){
    let dir=tempfile::tempdir().unwrap();let path=dir.path().join("mls.bin");
    let mut b=Client::create(LOCAL,&path,KEY).unwrap();let mut old=original(&mut b);
    let kp=b.key_package().unwrap();let (_,reset)=fresh(&kp,GROUP);
    b.inject_commit_failure().unwrap();
    assert!(matches!(b.replace_direct_group_checked(GROUP,3,EVENT1,NEW_PEER,&reset.welcome,&reset.commit),Err(Error::Storage(_))));
    assert_eq!(member_ids(&mut b),vec![OLD_PEER.to_vec(),LOCAL.to_vec()]);
    drop(b);let mut b=Client::open(LOCAL,&path,KEY).unwrap();
    let old_msg=old.encrypt(GROUP,b"previous state on disk").unwrap();assert_eq!(b.process_from(GROUP,&old_msg,OLD_PEER).unwrap(),Processed::Application(b"previous state on disk".to_vec()));
    let result=b.replace_direct_group_checked(GROUP,3,EVENT1,NEW_PEER,&reset.welcome,&reset.commit).unwrap();assert!(!result.duplicate);
    drop(b);let mut b=Client::open(LOCAL,&path,KEY).unwrap();
    assert!(b.replace_direct_group_checked(GROUP,3,EVENT1,NEW_PEER,&reset.welcome,&reset.commit).unwrap().duplicate);
}

#[test]
fn initial_marked_welcome_uses_same_checked_receipt_path(){
    let dir=tempfile::tempdir().unwrap();let path=dir.path().join("mls.bin");
    let mut b=Client::create(LOCAL,&path,KEY).unwrap();
    let (_,reset)=fresh(&b.key_package().unwrap(),GROUP);
    let r=b.replace_direct_group_checked(GROUP,1,EVENT1,NEW_PEER,&reset.welcome,&reset.commit).unwrap();
    assert!(!r.duplicate);assert_eq!(member_ids(&mut b),vec![NEW_PEER.to_vec(),LOCAL.to_vec()]);
}
