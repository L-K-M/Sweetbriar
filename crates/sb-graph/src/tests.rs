use super::*;

const ID: &str = "11111111-2222-4333-8444-555555555555";

fn refresh() -> Grant {
    Grant::Refresh(Secret::new(b"old+&".to_vec()))
}

#[test]
fn grants_encode_opaque_fields_and_rotate_credentials() {
    let code = Grant::Code {
        code: Secret::new(b"+&=".to_vec()),
        verifier: Secret::new(b"proof".to_vec()),
    };
    let body = form(ID, &code).unwrap();
    assert!(body.contains("code=%2B%26%3D&code_verifier=proof"));
    assert!(body.contains("redirect_uri=ch.lkmc.sweetbriar%3A%2F%2Fauth"));
    assert!(!body.contains("client_secret"));
    assert!(form("../common", &code).is_err());
    assert_eq!(
        token_path(Some(ID)).unwrap(),
        format!("/{ID}/oauth2/v2.0/token")
    );
    assert_eq!(
        token_path(None).unwrap(),
        "/organizations/oauth2/v2.0/token"
    );
    assert!(token_path(Some("../common")).is_err());
    assert!(token_path(Some("")).is_err());
    assert!(
        form(ID, &refresh())
            .unwrap()
            .ends_with("refresh_token=old%2B%26")
    );
    let response = br#"{"access_token":"access"}"#;
    assert!(matches!(
        session(response, code, OmittedScope::Requested),
        Err(Error::Access)
    ));
    assert_eq!(
        session(
            response,
            refresh(),
            OmittedScope::Stored {
                can_file: false,
                can_send: false,
            }
        )
        .unwrap()
        .1
        .expose(),
        b"old+&"
    );
    let (client, next) = session(
        br#"{"access_token":"access","refresh_token":"fresh"}"#,
        refresh(),
        OmittedScope::Stored {
            can_file: false,
            can_send: false,
        },
    )
    .unwrap();
    assert_eq!(next.expose(), b"fresh");
    let request = client
        .request(&path(&["messages", "a/b?c#d", "$value"]).unwrap())
        .unwrap();
    assert_eq!(request.uri(), "/v1.0/me/messages/a%2Fb%3Fc%23d/$value");
    assert_eq!(request.headers()["prefer"], r#"IdType="ImmutableId""#);
    assert!(request.headers()["authorization"].is_sensitive());
    assert!(path(&[".."]).is_err());
}

#[test]
fn refuse_untrusted_links_before_sending_bearer() {
    for bad in [
        "http://graph.microsoft.com/v1.0/me",
        "https://graph.microsoft.com.example.org/v1.0/me",
        "https://graph.microsoft.com@evil.example/v1.0/me",
        "https://evil@graph.microsoft.com/v1.0/me",
        "https://graph.microsoft.com:8443/v1.0/me",
        "https://graph.microsoft.com/v1.0/../beta/me",
        "/v1.0/me",
        "https://graph.microsoft.com/v1.0/me#foo",
    ] {
        assert!(graph_url(bad).is_err());
    }
}

#[test]
fn search_and_hidden_folders_are_told_from_the_others() {
    let folder = |text: &str| serde_json::from_str::<Folder>(text).unwrap();
    let plain = folder(r#"{"id":"a","displayName":"A","isHidden":false}"#);
    assert!(!plain.is_search() && !plain.is_hidden());
    assert!(folder(r#"{"id":"b","displayName":"B","isHidden":true}"#).is_hidden());
    let search =
        r##"{"@odata.type":"#microsoft.graph.mailSearchFolder","id":"c","displayName":"C"}"##;
    assert!(folder(search).is_search());
}

#[test]
fn delta_page_requires_an_unambiguous_checkpoint() {
    let link = "https://graph.microsoft.com/v1.0/me/messages/delta?$skiptoken=A%2BB==";
    let mut page: Page<Message> = serde_json::from_value(serde_json::json!({
        "value":[{"id":"A","isRead":false,"isDraft":false,"flag":{"flagStatus":"flagged"}},
                 {"id":"b","@removed":{"reason":"deleted"}}],
        "@odata.nextLink":link,
    }))
    .unwrap();
    assert_eq!(page.checkpoint(), Ok((link, false)));
    assert_eq!(page.value[0].flag.as_ref().unwrap().status, "flagged");
    assert!(page.value[1].removed.is_some());
    page.delta = Some(link.to_owned());
    assert!(page.checkpoint().is_err());
    page.next = None;
    assert_eq!(page.checkpoint(), Ok((link, true)));
    page.delta = None;
    assert!(page.checkpoint().is_err());
}

#[test]
fn an_entry_without_an_id_costs_the_page_nothing_else() {
    let page: Page<Message> = serde_json::from_value(serde_json::json!({
        "value":[{"id":"a"},{"isRead":true},{"id":null},{"id":7},{"id":"b"}],
    }))
    .unwrap();
    let ids: Vec<_> = page.value.iter().map(|entry| entry.id.as_str()).collect();
    assert_eq!(ids, ["a", "b"]);
    // Anything else that can't be read is still an error, not a loss.
    let bad = serde_json::json!({"value":[{"id":"a","isRead":"yes"}]});
    assert!(serde_json::from_value::<Page<Message>>(bad).is_err());
}

#[test]
fn write_access_requires_the_exact_delegated_permission() {
    for (scope, expected) in [
        ("Mail.Read", false),
        ("Mail.ReadWrite.Shared", false),
        ("https://example.org/Mail.ReadWrite", false),
        ("User.Read Mail.ReadWrite", true),
        ("https://graph.microsoft.com/Mail.ReadWrite", true),
    ] {
        let reply = serde_json::json!({"scope":scope,"access_token":"access"});
        assert_eq!(
            session(
                reply.to_string().as_bytes(),
                refresh(),
                OmittedScope::Requested,
            )
            .unwrap()
            .0
            .can_file(),
            expected
        );
    }
}

#[test]
fn omitted_scope_inherits_requested_grants_on_a_code_grant() {
    let code = Grant::Code {
        code: Secret::new(b"code".to_vec()),
        verifier: Secret::new(b"proof".to_vec()),
    };
    let (client, _) = session(
        br#"{"access_token":"access","refresh_token":"refresh"}"#,
        code,
        OmittedScope::Requested,
    )
    .unwrap();
    assert!(client.can_file());
    assert!(client.can_send());
}

#[test]
fn refresh_preserves_stored_grants_only_when_scope_is_omitted() {
    for (stored_file, stored_send) in [(false, false), (true, true), (false, true)] {
        let (client, _) = session(
            br#"{"access_token":"access"}"#,
            refresh(),
            OmittedScope::Stored {
                can_file: stored_file,
                can_send: stored_send,
            },
        )
        .unwrap();
        assert_eq!(client.can_file(), stored_file);
        assert_eq!(client.can_send(), stored_send);
    }

    let (client, _) = session(
        br#"{"access_token":"access","scope":"Mail.Read"}"#,
        refresh(),
        OmittedScope::Stored {
            can_file: true,
            can_send: true,
        },
    )
    .unwrap();
    assert!(!client.can_file());
    assert!(!client.can_send());
}

#[test]
fn submit_requires_its_own_grant_and_encodes_the_entire_message() {
    use base64::{Engine as _, engine::general_purpose::STANDARD};
    use http_body_util::BodyExt;
    let mime = b"From: test@example.org\r\n\r\nbody\r\n\0\xff";
    for scope in [
        "Mail.ReadWrite",
        "Mail.Send.Shared",
        "https://example.org/Mail.Send",
    ] {
        let tokens = serde_json::json!({"access_token":"test","scope":scope});
        let (client, _) = session(
            tokens.to_string().as_bytes(),
            refresh(),
            OmittedScope::Requested,
        )
        .unwrap();
        assert!(matches!(client.submission(mime), Err(Error::Access)));
    }
    let (client,_)=session(br#"{"access_token":"test","scope":"Mail.ReadWrite https://graph.microsoft.com/Mail.Send"}"#,refresh(),OmittedScope::Requested).unwrap();
    let request = client.submission(mime).unwrap().0;
    assert_eq!(request.method(), hyper::Method::POST);
    assert_eq!(request.uri(), "/v1.0/me/sendMail");
    assert_eq!(request.headers()["content-type"], "text/plain");
    assert!(request.headers()["authorization"].is_sensitive());
    let encoded = tokio::runtime::Builder::new_current_thread()
        .build()
        .unwrap()
        .block_on(request.into_body().collect())
        .unwrap()
        .to_bytes();
    assert_eq!(STANDARD.decode(encoded).unwrap(), mime);
}
