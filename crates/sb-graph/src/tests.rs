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
    let body = form(ID, ID, &code).unwrap();
    assert!(body.contains("code=%2B%26%3D&code_verifier=proof"));
    assert!(body.contains("redirect_uri=ch.lkmc.sweetbriar%3A%2F%2Fauth"));
    assert!(!body.contains("client_secret"));
    assert!(form("../common", ID, &code).is_err());
    assert!(
        form(ID, ID, &refresh())
            .unwrap()
            .ends_with("refresh_token=old%2B%26")
    );
    let response = br#"{"access_token":"access"}"#;
    assert!(matches!(session(response, code), Err(Error::Access)));
    assert_eq!(session(response, refresh()).unwrap().1.expose(), b"old+&");
    let (client, next) = session(
        br#"{"access_token":"access","refresh_token":"fresh"}"#,
        refresh(),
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
            session(reply.to_string().as_bytes(), refresh())
                .unwrap()
                .0
                .can_file(),
            expected
        );
    }
}
