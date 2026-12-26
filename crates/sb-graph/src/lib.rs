//! Microsoft Graph v1.0, delegated and read only (spec/04-sync-graph).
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
    Network,
    Access,
    Unauthorized,
    Throttle(u64),
    Missing,
    Expired,
    TooLarge,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Profile {
    pub id: String,
    pub user_principal_name: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Folder {
    pub id: String,
    pub display_name: Option<String>,
    #[serde(rename = "@removed")]
    pub removed: Option<serde_json::Value>,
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

#[derive(Deserialize)]
pub struct Page<T> {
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

fn form(tenant: &str, client: &str, grant: &Grant) -> Result<String, Error> {
    for id in [tenant, client] {
        id.parse::<Uuid>().map_err(|_| Error::Invalid)?;
    }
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

pub struct Client {
    graph: Endpoint,
    access: Secret,
}

#[derive(Deserialize)]
struct Tokens {
    access_token: String,
    refresh_token: Option<String>,
}

fn session(bytes: &[u8], grant: Grant) -> Result<(Client, Secret), Error> {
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
    Ok((
        Client {
            graph: Endpoint::new(GRAPH),
            access,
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

impl Client {
    /// Synthetic responses for the engine's offline sync tests.
    #[cfg(feature = "test-seams")]
    pub fn scripted(steps: Vec<(&'static str, Result<&'static str, Error>)>) -> Self {
        let mut graph = Endpoint::new(GRAPH);
        graph.script = Some(steps.into());
        Self {
            graph,
            access: Secret::new(b"test".to_vec()),
        }
    }

    pub async fn sign_in(
        tenant: &str,
        client: &str,
        grant: Grant,
    ) -> Result<(Self, Secret), Error> {
        let body = form(tenant, client, &grant)?;
        let request = Request::post(format!("/{tenant}/oauth2/v2.0/token"))
            .header("Host", LOGIN)
            .header("Content-Type", "application/x-www-form-urlencoded")
            .body(Full::new(Bytes::from_owner(Zeroizing::new(
                body.into_bytes(),
            ))))
            .map_err(|_| Error::Invalid)?;
        let response = Endpoint::new(LOGIN).send(request, 256 * 1024).await?;
        session(&response, grant)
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
        url.set_query(Some("$select=id,userPrincipalName"));
        self.read(url).await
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
