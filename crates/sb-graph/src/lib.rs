//! Microsoft Graph v1.0, delegated (spec/04-sync-graph).
#![forbid(unsafe_code)]

mod http;

use bytes::Bytes;
use http_body_util::Full;
use hyper::{Request, header::HeaderValue};
use sb_types::{id::Uuid, secret::Secret};
use serde::{Deserialize, de::DeserializeOwned};
use url::{Url, form_urlencoded};
use zeroize::Zeroizing;

use http::{Endpoint, GRAPH, LOGIN, graph_url};

const JSON_LIMIT: usize = 8 * 1024 * 1024;
const MIME_LIMIT: usize = 200 * 1024 * 1024;
const REDIRECT: &str = "ch.lkmc.sweetbriar://auth";

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Error {
    Invalid,
    /// No connection was established, so no request byte could have
    /// been written.
    NotSent,
    Network,
    Access,
    /// Only an administrator can allow the app or this user to use it.
    Administrator,
    Unauthorized,
    Throttle(u64),
    /// A send submission reached Microsoft, which answered 503 with
    /// this delay. Its outcome is unknown, so it must not be retried.
    ThrottleAfterSend(u64),
    Missing,
    Expired,
    TooLarge,
    Rejected,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Profile {
    pub id: String,
    pub user_principal_name: String,
    pub mail: Option<String>,
    pub display_name: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Folder {
    pub id: String,
    pub display_name: Option<String>,
    #[serde(rename = "@removed")]
    pub removed: Option<serde_json::Value>,
    #[serde(rename = "@odata.type")]
    kind: Option<String>,
    is_hidden: Option<bool>,
}

impl Folder {
    /// A view of messages that live in other folders.
    pub fn is_search(&self) -> bool {
        self.kind
            .as_deref()
            .is_some_and(|kind| kind.ends_with(".mailSearchFolder"))
    }

    /// One that mail apps don't show.
    pub fn is_hidden(&self) -> bool {
        self.is_hidden == Some(true)
    }
}

/// A change names the ID and, after the first listing, only the
/// properties that changed.
#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Message {
    pub id: String,
    pub is_read: Option<bool>,
    pub is_draft: Option<bool>,
    pub flag: Option<Flag>,
    #[serde(rename = "@removed")]
    pub removed: Option<serde_json::Value>,
}

#[derive(Deserialize)]
pub struct Flag {
    #[serde(rename = "flagStatus")]
    pub status: String,
}

/// The entries that say which item they are about. One that doesn't can't
/// be stored or asked for again, and must not cost the page its others.
fn identified<'de, D, T>(from: D) -> Result<Vec<T>, D::Error>
where
    D: serde::Deserializer<'de>,
    T: serde::de::DeserializeOwned,
{
    Vec::<serde_json::Value>::deserialize(from)?
        .into_iter()
        .filter(|entry| entry.get("id").is_some_and(serde_json::Value::is_string))
        .map(|entry| serde_json::from_value(entry).map_err(serde::de::Error::custom))
        .collect()
}

#[derive(Deserialize)]
pub struct Page<T> {
    #[serde(
        deserialize_with = "identified",
        bound(deserialize = "T: serde::de::DeserializeOwned")
    )]
    pub value: Vec<T>,
    #[serde(rename = "@odata.nextLink")]
    next: Option<String>,
    #[serde(rename = "@odata.deltaLink")]
    delta: Option<String>,
}

impl<T> Page<T> {
    /// A checkpoint is valid only for one unambiguous continuation.
    pub fn checkpoint(&self) -> Result<(&str, bool), Error> {
        let (link, done) = match (&self.next, &self.delta) {
            (Some(next), None) => (next, false),
            (None, Some(delta)) => (delta, true),
            _ => return Err(Error::Invalid),
        };
        graph_url(link)?;
        Ok((link, done))
    }
}

pub enum Grant {
    Code { code: Secret, verifier: Secret },
    Refresh(Secret),
}

/// What an omitted OAuth `scope` field means (RFC 6749 §5.1): the
/// requested grants on a fresh code exchange, or the account's stored
/// grants on a refresh.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum OmittedScope {
    Requested,
    Stored { can_file: bool, can_send: bool },
}

/// Where a grant is redeemed: the tenant's own address, or the shared one
/// that takes a work or school account of any tenant.
fn token_path(tenant: Option<&str>) -> Result<String, Error> {
    if let Some(id) = tenant {
        id.parse::<Uuid>().map_err(|_| Error::Invalid)?;
    }
    Ok(format!(
        "/{}/oauth2/v2.0/token",
        tenant.unwrap_or("organizations")
    ))
}

fn form(client: &str, grant: &Grant) -> Result<String, Error> {
    client.parse::<Uuid>().map_err(|_| Error::Invalid)?;
    fn field(secret: &Secret) -> Result<&str, Error> {
        std::str::from_utf8(secret.expose())
            .ok()
            .filter(|s| !s.is_empty() && s.len() <= 65536)
            .ok_or(Error::Invalid)
    }
    let mut body = form_urlencoded::Serializer::new(String::new());
    body.append_pair("client_id", client);
    match grant {
        Grant::Code { code, verifier } => body
            .append_pair("grant_type", "authorization_code")
            .append_pair("redirect_uri", REDIRECT)
            .append_pair("code", field(code)?)
            .append_pair("code_verifier", field(verifier)?),
        Grant::Refresh(token) => body
            .append_pair("grant_type", "refresh_token")
            .append_pair("refresh_token", field(token)?),
    };
    Ok(body.finish())
}

/// Single-use delegated submission. Never log the headers or body.
pub struct Submission(Request<Full<Bytes>>);

pub struct Client {
    graph: Endpoint,
    access: Secret,
    can_file: bool,
    can_send: bool,
}

#[derive(Deserialize)]
struct Tokens {
    scope: Option<String>,
    access_token: String,
    refresh_token: Option<String>,
}

fn has_scope(scopes: &str, required: &str) -> bool {
    scopes.split_ascii_whitespace().any(|s| {
        s.strip_prefix("https://graph.microsoft.com/")
            .unwrap_or(s)
            .eq_ignore_ascii_case(required)
    })
}

fn session(
    bytes: &[u8],
    grant: Grant,
    omitted_scope: OmittedScope,
) -> Result<(Client, Secret), Error> {
    let tokens: Tokens = serde_json::from_slice(bytes).map_err(|_| Error::Invalid)?;
    let access = Secret::new(tokens.access_token.into_bytes());
    let refresh = match (tokens.refresh_token, grant) {
        (Some(token), _) => Secret::new(token.into_bytes()),
        (None, Grant::Refresh(token)) => token,
        _ => return Err(Error::Access),
    };
    if access.expose().is_empty() || refresh.expose().is_empty() {
        return Err(Error::Access);
    }
    let (can_file, can_send) = match tokens.scope.as_deref() {
        Some(scopes) => (
            has_scope(scopes, "Mail.ReadWrite"),
            has_scope(scopes, "Mail.Send"),
        ),
        None => match omitted_scope {
            OmittedScope::Requested => (true, true),
            OmittedScope::Stored { can_file, can_send } => (can_file, can_send),
        },
    };
    Ok((
        Client {
            graph: Endpoint::new(GRAPH),
            access,
            can_file,
            can_send,
        },
        refresh,
    ))
}

fn path(segments: &[&str]) -> Result<Url, Error> {
    let mut url = graph_url("https://graph.microsoft.com/v1.0/me")?;
    for segment in segments {
        if matches!(*segment, "" | "." | "..")
            || segment.len() > 1024
            || segment.contains(char::is_control)
        {
            return Err(Error::Invalid);
        }
        url.path_segments_mut()
            .map_err(|_| Error::Invalid)?
            .push(segment);
    }
    Ok(url)
}

fn target(url: &Url) -> &str {
    &url[url::Position::BeforePath..]
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Location {
    pub id: String,
    pub parent_folder_id: String,
    pub is_read: bool,
    pub flag: Flag,
}

pub enum Edit<'a> {
    Move(&'a str),
    Read(bool),
    Star(bool),
}

impl Client {
    pub fn can_send(&self) -> bool {
        self.can_send
    }

    #[cfg(feature = "test-seams")]
    pub fn with_sending(mut self) -> Self {
        self.can_send = true;
        self
    }

    /// Prepare the exact request before the Out Box commits the send boundary.
    pub fn submission(&self, mime: &[u8]) -> Result<Submission, Error> {
        use base64::{Engine as _, engine::general_purpose::STANDARD};
        if !self.can_send || mime.is_empty() {
            return Err(Error::Access);
        }
        let mut request = self.request(&path(&["sendMail"])?)?;
        *request.method_mut() = hyper::Method::POST;
        request
            .headers_mut()
            .insert("Content-Type", HeaderValue::from_static("text/plain"));
        *request.body_mut() = Full::new(Bytes::from_owner(Zeroizing::new(
            STANDARD.encode(mime).into_bytes(),
        )));
        Ok(Submission(request))
    }

    pub async fn submit(&mut self, submission: Submission) -> Result<(), Error> {
        self.graph
            .send_as(submission.0, 0, hyper::StatusCode::ACCEPTED)
            .await
            .map(|_| ())
    }

    pub fn can_file(&self) -> bool {
        self.can_file
    }

    #[cfg(feature = "test-seams")]
    pub fn with_filing(mut self) -> Self {
        self.can_file = true;
        self
    }

    pub async fn special_folder(&mut self, name: &str) -> Result<Folder, Error> {
        let mut url = path(&["mailFolders", name])?;
        url.set_query(Some("$select=id,displayName"));
        self.read(url).await
    }

    pub async fn location(&mut self, id: &str) -> Result<Location, Error> {
        let mut url = path(&["messages", id])?;
        url.set_query(Some("$select=id,parentFolderId,isRead,flag"));
        self.read(url).await
    }

    pub async fn edit(&mut self, id: &str, edit: Edit<'_>) -> Result<Location, Error> {
        use hyper::{Method, StatusCode};
        use serde_json::json;
        if !self.can_file {
            return Err(Error::Access);
        }
        let (url, method, expected, body) = match edit {
            Edit::Move(to) => (
                path(&["messages", id, "move"])?,
                Method::POST,
                StatusCode::CREATED,
                json!({"destinationId":to}),
            ),
            Edit::Read(read) => (
                path(&["messages", id])?,
                Method::PATCH,
                StatusCode::OK,
                json!({"isRead":read}),
            ),
            Edit::Star(star) => (
                path(&["messages", id])?,
                Method::PATCH,
                StatusCode::OK,
                json!({"flag":{"flagStatus":if star {"flagged"}else{"notFlagged"}}}),
            ),
        };
        let mut request = self.request(&url)?;
        *request.method_mut() = method;
        request
            .headers_mut()
            .insert("Content-Type", HeaderValue::from_static("application/json"));
        *request.body_mut() = Full::new(Bytes::from(body.to_string()));
        let bytes = self.graph.send_as(request, JSON_LIMIT, expected).await?;
        serde_json::from_slice(&bytes).map_err(|_| Error::Invalid)
    }

    /// Synthetic responses for the engine's offline sync tests.
    #[cfg(feature = "test-seams")]
    pub fn scripted(steps: Vec<(&'static str, Result<&'static str, Error>)>) -> Self {
        let mut graph = Endpoint::new(GRAPH);
        graph.script = Some(steps.into());
        Self {
            graph,
            can_file: false,
            can_send: false,
            access: Secret::new(b"test".to_vec()),
        }
    }

    /// Without a tenant the account decides which one it is; ask
    /// [`Client::organization`] for it.
    pub async fn sign_in(
        tenant: Option<&str>,
        client: &str,
        grant: Grant,
        omitted_scope: OmittedScope,
    ) -> Result<(Self, Secret), Error> {
        let body = form(client, &grant)?;
        let request = Request::post(token_path(tenant)?)
            .header("Host", LOGIN)
            .header("Content-Type", "application/x-www-form-urlencoded")
            .body(Full::new(Bytes::from_owner(Zeroizing::new(
                body.into_bytes(),
            ))))
            .map_err(|_| Error::Invalid)?;
        let response = Endpoint::new(LOGIN).send(request, 256 * 1024).await?;
        session(&response, grant, omitted_scope)
    }

    fn request(&self, url: &Url) -> Result<Request<Full<Bytes>>, Error> {
        let mut value = Zeroizing::new(b"Bearer ".to_vec());
        value.extend_from_slice(self.access.expose());
        let mut auth = HeaderValue::from_bytes(&value).map_err(|_| Error::Invalid)?;
        auth.set_sensitive(true);
        Request::get(target(url))
            .header("Host", GRAPH)
            .header("Authorization", auth)
            .header("Prefer", r#"IdType="ImmutableId""#)
            .body(Full::default())
            .map_err(|_| Error::Invalid)
    }

    async fn read<T: DeserializeOwned>(&mut self, url: Url) -> Result<T, Error> {
        let bytes = self.graph.send(self.request(&url)?, JSON_LIMIT).await?;
        serde_json::from_slice(&bytes).map_err(|_| Error::Invalid)
    }

    pub async fn profile(&mut self) -> Result<Profile, Error> {
        let mut url = path(&[])?;
        url.set_query(Some("$select=id,userPrincipalName,mail,displayName"));
        self.read(url).await
    }

    /// The ID of the tenant that signed the user in.
    pub async fn organization(&mut self) -> Result<String, Error> {
        #[derive(Deserialize)]
        struct Organization {
            id: String,
        }
        #[derive(Deserialize)]
        struct Organizations {
            value: Vec<Organization>,
        }
        let url = graph_url("https://graph.microsoft.com/v1.0/organization?$select=id")?;
        let found: Organizations = self.read(url).await?;
        let [Organization { id }] = &found.value[..] else {
            return Err(Error::Invalid);
        };
        let id: Uuid = id
            .to_ascii_lowercase()
            .parse()
            .map_err(|_| Error::Invalid)?;
        Ok(id.to_string())
    }

    pub async fn inbox(&mut self) -> Result<Folder, Error> {
        self.read(path(&["mailFolders", "inbox"])?).await
    }

    pub async fn folders(&mut self, next: Option<&str>) -> Result<Page<Folder>, Error> {
        let url = match next {
            Some(link) => graph_url(link)?,
            None => path(&["mailFolders", "delta"])?,
        };
        self.read(url).await
    }

    pub async fn messages(
        &mut self,
        folder: &str,
        cursor: Option<&str>,
    ) -> Result<Page<Message>, Error> {
        let url = match cursor {
            Some(link) => graph_url(link)?,
            None => {
                let mut url = path(&["mailFolders", folder, "messages", "delta"])?;
                url.set_query(Some("$select=id,isRead,isDraft,flag"));
                url
            }
        };
        self.read(url).await
    }

    /// One message's flags, for a change that names only some of them.
    pub async fn message(&mut self, id: &str) -> Result<Message, Error> {
        let mut url = path(&["messages", id])?;
        url.set_query(Some("$select=id,isRead,isDraft,flag"));
        self.read(url).await
    }

    pub async fn mime(&mut self, id: &str) -> Result<Zeroizing<Vec<u8>>, Error> {
        let request = self.request(&path(&["messages", id, "$value"])?)?;
        let bytes = self.graph.send(request, MIME_LIMIT).await?;
        if bytes.is_empty() {
            return Err(Error::Invalid);
        }
        Ok(bytes)
    }
}

#[cfg(test)]
mod tests;
