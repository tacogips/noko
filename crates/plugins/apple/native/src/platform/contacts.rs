use super::PlatformCapabilities;
use crate::ContactDto;
use noko_plugin_apple_core::AppleError;
use serde_json::json;
const SCRIPT: &str = r#"
ObjC.import('Contacts');
const store=$.CNContactStore.alloc.init;
const keys=[$.CNContactIdentifierKey,$.CNContactGivenNameKey,$.CNContactFamilyNameKey,$.CNContactPhoneNumbersKey];
const pred=$.CNContact.predicateForContactsMatchingName($(input.query));
const contacts=ObjC.unwrap(store.unifiedContactsMatchingPredicateKeysToFetchError(pred,keys,null));
if (!contacts) throw Error('contacts failed');
JSON.stringify(contacts.slice(0,100).map(c=>({id:ObjC.unwrap(c.identifier),name:[ObjC.unwrap(c.givenName),ObjC.unwrap(c.familyName)].filter(Boolean).join(' '),phone_numbers:(ObjC.unwrap(c.phoneNumbers)||[]).map(p=>ObjC.unwrap(p.value.stringValue))})));
"#;
impl PlatformCapabilities {
    pub(super) fn search_contacts(&self, query: &str) -> Result<Vec<ContactDto>, AppleError> {
        self.json_script(&json!({"query":query}), SCRIPT)
    }
}
