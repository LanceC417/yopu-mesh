//! Stores only the machine private key in the OS asset vault. Node and network-lock
//! keys, account credentials and access tokens must never be stored under this alias.
pub(super) type MachineKey = [u8; 32];

pub(super) fn valid(key: &MachineKey) -> bool {
    key.iter().any(|byte| *byte != 0)
}

#[cfg(target_env = "ohos")]
mod platform {
    use super::{MachineKey, valid};
    use std::ptr::null_mut;
    const ALIAS: &[u8] = b"ymesh_device_machine_v1";
    // Layout and enum values from the HarmonyOS NDK asset/asset_type.h.
    const SECRET: u32 = 0x30000001;
    const ALIAS_TAG: u32 = 0x30000002;
    const ACCESSIBILITY: u32 = 0x20000003;
    const SYNC_TYPE: u32 = 0x20000010;
    const IS_PERSISTENT: u32 = 0x10000011;
    const RETURN_TYPE: u32 = 0x20000040;
    const CONFLICT_RESOLUTION: u32 = 0x20000044;
    const NOT_FOUND: i32 = 24000002;

    #[repr(C)]
    #[derive(Clone, Copy)]
    struct Blob { size: u32, data: *mut u8 }
    #[repr(C)]
    union Value { boolean: bool, u32_value: u32, blob: Blob }
    #[repr(C)]
    struct Attr { tag: u32, value: Value }
    #[repr(C)]
    struct AssetResult { count: u32, attrs: *mut Attr }
    #[repr(C)]
    struct ResultSet { count: u32, results: *mut AssetResult }

    #[link(name = "asset_ndk.z")]
    unsafe extern "C" {
        fn OH_Asset_Query(query: *const Attr, count: u32, result: *mut ResultSet) -> i32;
        fn OH_Asset_ParseAttr(result: *const AssetResult, tag: u32) -> *mut Attr;
        fn OH_Asset_FreeResultSet(result: *mut ResultSet);
        fn OH_Asset_Add(attrs: *const Attr, count: u32) -> i32;
        fn OH_Asset_Remove(attrs: *const Attr, count: u32) -> i32;
    }

    fn bytes(tag: u32, data: &[u8]) -> Attr {
        Attr { tag, value: Value { blob: Blob { size: data.len() as u32, data: data.as_ptr() as *mut u8 } } }
    }
    fn number(tag: u32, value: u32) -> Attr { Attr { tag, value: Value { u32_value: value } } }
    fn boolean(tag: u32, value: bool) -> Attr { Attr { tag, value: Value { boolean: value } } }

    pub(super) fn load() -> Result<Option<MachineKey>, i32> {
        let query = [bytes(ALIAS_TAG, ALIAS), number(RETURN_TYPE, 0)];
        let mut set = ResultSet { count: 0, results: null_mut() };
        let code = unsafe { OH_Asset_Query(query.as_ptr(), query.len() as u32, &mut set) };
        if code == NOT_FOUND { return Ok(None); }
        if code != 0 { return Err(code); }
        // Never reinterpret a corrupt/ambiguous result as absence or create a new identity.
        let result = (|| {
            if set.count != 1 || set.results.is_null() { return Err(-1); }
            let attr = unsafe { OH_Asset_ParseAttr(set.results, SECRET) };
            if attr.is_null() { return Err(-1); }
            let blob = unsafe { (*attr).value.blob };
            if blob.size != 32 || blob.data.is_null() { return Err(-1); }
            let mut key = [0u8; 32];
            unsafe { std::ptr::copy_nonoverlapping(blob.data, key.as_mut_ptr(), 32); }
            if valid(&key) { Ok(Some(key)) } else { Err(-1) }
        })();
        unsafe { OH_Asset_FreeResultSet(&mut set); }
        result
    }

    pub(super) fn remember(key: &MachineKey) -> Result<(), i32> {
        if !valid(key) { return Err(-1); }
        if load()?.as_ref() == Some(key) { return Ok(()); }
        let attrs = [
            bytes(ALIAS_TAG, ALIAS), bytes(SECRET, key),
            number(ACCESSIBILITY, 1), // first unlock
            number(SYNC_TYPE, 0), // never sync across devices
            boolean(IS_PERSISTENT, true), number(CONFLICT_RESOLUTION, 0),
        ];
        let code = unsafe { OH_Asset_Add(attrs.as_ptr(), attrs.len() as u32) };
        if code != 0 { return Err(code); }
        if load()?.as_ref() == Some(key) { Ok(()) } else { Err(-1) }
    }

    pub(super) fn clear() -> Result<(), i32> {
        let query = [bytes(ALIAS_TAG, ALIAS)];
        let code = unsafe { OH_Asset_Remove(query.as_ptr(), query.len() as u32) };
        if code != 0 && code != NOT_FOUND { return Err(code); }
        if load()?.is_none() { Ok(()) } else { Err(-1) }
    }
}

// Desktop test builds cannot access the phone OS vault. The pure key generation
// function is tested with supplied machine keys; true-device persistence is a separate gate.
#[cfg(not(target_env = "ohos"))]
mod platform {
    use super::MachineKey;
    pub(super) fn load() -> Result<Option<MachineKey>, i32> { Ok(None) }
    pub(super) fn remember(_: &MachineKey) -> Result<(), i32> { Ok(()) }
    pub(super) fn clear() -> Result<(), i32> { Ok(()) }
}

pub(super) fn load() -> Result<Option<MachineKey>, i32> { platform::load() }
pub(super) fn remember(key: &MachineKey) -> Result<(), i32> { platform::remember(key) }
pub(super) fn clear() -> Result<(), i32> { platform::clear() }
