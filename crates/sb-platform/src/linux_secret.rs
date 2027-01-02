//! Binary credentials via the desktop's libsecret. Resolve the library
//! at runtime so headless clients without GNOME can open local archives.
use sb_types::secret::{Secret, SecretError, SecretStore, valid_credential_ref};
use std::ffi::{CString, c_char, c_int, c_void};
use std::ptr::{null, null_mut};

type Ptr = *mut c_void;
type Text = *const c_char;

type SchemaNewFn = unsafe extern "C" fn(Text, c_int, ...) -> Ptr;
type SchemaUnrefFn = unsafe extern "C" fn(Ptr);
type LookupFn = unsafe extern "C" fn(Ptr, Ptr, *mut Ptr, ...) -> Ptr;
type StoreFn = unsafe extern "C" fn(Ptr, Text, Text, Ptr, Ptr, *mut Ptr, ...) -> c_int;
type ClearFn = unsafe extern "C" fn(Ptr, Ptr, *mut Ptr, ...) -> c_int;
type ValueNewFn = unsafe extern "C" fn(Text, isize, Text) -> Ptr;
type ValueGetFn = unsafe extern "C" fn(Ptr, *mut usize) -> Text;
type ValueUnrefFn = unsafe extern "C" fn(Ptr);
type ErrorFreeFn = unsafe extern "C" fn(Ptr);
pub struct PlatformSecrets {
    schema_new: SchemaNewFn,
    schema_unref: SchemaUnrefFn,
    lookup: LookupFn,
    store: StoreFn,
    clear: ClearFn,
    value_new: ValueNewFn,
    value_get: ValueGetFn,
    value_unref: ValueUnrefFn,
    error_free: ErrorFreeFn,
}

impl PlatformSecrets {
    pub fn new() -> Result<Self, SecretError> {
        // SAFETY: static terminated soname. Keep the module loaded for
        // process lifetime because libsecret registers global GTypes.
        let lib = unsafe { libc::dlopen(c"libsecret-1.so.0".as_ptr(), libc::RTLD_NOW) };
        if lib.is_null() {
            return Err(SecretError::Unavailable);
        }
        macro_rules! symbol {
            ($name:literal, $sig:ty) => {{
                // SAFETY: static terminated symbol on a live handle. Each
                // field below follows the corresponding libsecret-1 ABI.
                let address = unsafe { libc::dlsym(lib, $name.as_ptr()) };
                if address.is_null() {
                    return Err(SecretError::Unavailable);
                }
                // SAFETY: signatures above match the named C functions.
                unsafe { std::mem::transmute::<Ptr, $sig>(address) }
            }};
        }
        Ok(Self {
            schema_new: symbol!(c"secret_schema_new", SchemaNewFn),
            schema_unref: symbol!(c"secret_schema_unref", SchemaUnrefFn),
            lookup: symbol!(c"secret_password_lookup_binary_sync", LookupFn),
            store: symbol!(c"secret_password_store_binary_sync", StoreFn),
            clear: symbol!(c"secret_password_clear_sync", ClearFn),
            value_new: symbol!(c"secret_value_new", ValueNewFn),
            value_get: symbol!(c"secret_value_get", ValueGetFn),
            value_unref: symbol!(c"secret_value_unref", ValueUnrefFn),
            error_free: symbol!(c"g_error_free", ErrorFreeFn),
        })
    }

    fn call<T>(
        &self,
        key: &str,
        op: impl FnOnce(Ptr, Text, *mut Ptr) -> T,
    ) -> Result<T, SecretError> {
        if !valid_credential_ref(key) {
            return Err(SecretError::InvalidRef);
        }
        let key = CString::new(key).map_err(|_| SecretError::InvalidRef)?;
        let mut error = null_mut();
        // SAFETY: one string attribute (SECRET_SCHEMA_ATTRIBUTE_STRING
        // = 0), NULL sentinel. Both schema and key outlive the sync call.
        unsafe {
            let schema = (self.schema_new)(
                c"ch.lkmc.Sweetbriar".as_ptr(),
                0,
                c"ref".as_ptr(),
                0i32,
                null::<c_char>(),
            );
            if schema.is_null() {
                return Err(SecretError::Unavailable);
            }
            let result = op(schema, key.as_ptr(), &mut error);
            (self.schema_unref)(schema);
            if !error.is_null() {
                (self.error_free)(error);
                return Err(SecretError::Unavailable);
            }
            Ok(result)
        }
    }
}

impl SecretStore for PlatformSecrets {
    fn get(&self, key: &str) -> Result<Secret, SecretError> {
        // SAFETY: call supplies live arguments, the attribute list
        // terminates in NULL. The returned value owns its bytes until unref.
        unsafe {
            let value = self.call(key, |schema, key, error| {
                (self.lookup)(
                    schema,
                    null_mut(),
                    error,
                    c"ref".as_ptr(),
                    key,
                    null::<c_char>(),
                )
            })?;
            if value.is_null() {
                return Err(SecretError::NotFound);
            }
            let mut len = 0;
            let data = (self.value_get)(value, &mut len);
            let result = if data.is_null() {
                Err(SecretError::Refused)
            } else {
                Ok(Secret::new(
                    std::slice::from_raw_parts(data.cast(), len).to_vec(),
                ))
            };
            (self.value_unref)(value);
            result
        }
    }

    fn set(&self, key: &str, secret: &Secret) -> Result<(), SecretError> {
        let data = secret.expose();
        // SAFETY: value_new copies the borrowed slice. The sync call
        // borrows the value and the terminated attributes only until return.
        let stored = self.call(key, |schema, key, error| unsafe {
            let value = (self.value_new)(
                data.as_ptr().cast(),
                data.len() as isize,
                c"application/octet-stream".as_ptr(),
            );
            if value.is_null() {
                return 0;
            }
            let ok = (self.store)(
                schema,
                null(),
                c"Sweetbriar".as_ptr(),
                value,
                null_mut(),
                error,
                c"ref".as_ptr(),
                key,
                null::<c_char>(),
            );
            (self.value_unref)(value);
            ok
        })?;
        (stored != 0).then_some(()).ok_or(SecretError::Refused)
    }

    fn delete(&self, key: &str) -> Result<(), SecretError> {
        // SAFETY: same schema, key lifetime and sentinel as lookup.
        let cleared = self.call(key, |schema, key, error| unsafe {
            (self.clear)(
                schema,
                null_mut(),
                error,
                c"ref".as_ptr(),
                key,
                null::<c_char>(),
            )
        })?;
        (cleared != 0).then_some(()).ok_or(SecretError::NotFound)
    }
}

#[test]
#[ignore = "requires a disposable Secret Service session"]
fn linux_secret_round_trip() {
    let store = PlatformSecrets::new().unwrap();
    let key = "test/linux-round-trip";
    assert_eq!(store.get("../").unwrap_err(), SecretError::InvalidRef);
    assert_eq!(store.get(key).unwrap_err(), SecretError::NotFound);
    for bytes in [b"first".as_slice(), b"\0\xffbinary"] {
        store.set(key, &Secret::new(bytes.to_vec())).unwrap();
        assert_eq!(store.get(key).unwrap().expose(), bytes);
    }
    store.delete(key).unwrap();
    assert_eq!(store.get(key).unwrap_err(), SecretError::NotFound);
}
