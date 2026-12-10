use super::PlatformCapabilities;
use crate::{AxNodeDto, PhoneActionKind, PhoneActionResult};
use noko_plugin_apple_core::AppleError;
use serde_json::json;
const SNAPSHOT: &str = r#"
const se=Application('System Events'); const p=se.processes.byName('FaceTime'); let count=0;
function node(e,depth) { if(++count>500) throw Error('node limit'); let children=[]; if(depth<6) { let c=e.uiElements(); for(let i=0;i<c.length && count<500;i++) children.push(node(c[i],depth+1)); } let role='',title=''; try {role=e.role()} catch(_) {} try {title=e.title() || ''} catch(_) {} return {role:role,title:title,children:children}; }
JSON.stringify(node(p,0));
"#;
const ACTION: &str = r#"
const se=Application('System Events'); const p=se.processes.byName('FaceTime'); let count=0;
function find(e,depth) { if(++count>500 || depth>6) return null; let role='',title=''; try {role=e.role(); title=e.title() || ''} catch(_) {} if(role==='AXButton' && title===input.title) return e; for(const c of e.uiElements()) {let x=find(c,depth+1); if(x) return x;} return null; }
const button=find(p,0); if(!button || button.role()!=='AXButton' || button.title()!==input.title) throw Error('button unavailable'); button.click(); JSON.stringify({accepted:true});
"#;
impl PlatformCapabilities {
    pub(super) fn snapshot(&self) -> Result<AxNodeDto, AppleError> {
        self.json_script(&json!({}), SNAPSHOT)
    }
    pub(super) fn action(
        &self,
        kind: PhoneActionKind,
        target: &str,
    ) -> Result<PhoneActionResult, AppleError> {
        if matches!(kind, PhoneActionKind::Place) {
            if target.is_empty()
                || target.len() > 64
                || !target
                    .chars()
                    .enumerate()
                    .all(|(i, c)| c.is_ascii_digit() || (i == 0 && c == '+'))
                || !target.chars().any(|c| c.is_ascii_digit())
            {
                return Err(AppleError::NativeFailure);
            }
            self.process("/usr/bin/open", vec![format!("tel:{target}")])?;
            return Ok(PhoneActionResult { accepted: true });
        }
        let title = match kind {
            PhoneActionKind::Answer => "Answer",
            PhoneActionKind::Decline => "Decline",
            PhoneActionKind::End => "End",
            PhoneActionKind::Mute => "Mute",
            PhoneActionKind::Unmute => "Unmute",
            PhoneActionKind::Hold => "Hold",
            PhoneActionKind::Resume => "Resume",
            PhoneActionKind::Place => unreachable!(),
        };
        self.json_script(&json!({"title":title}), ACTION)
    }
}
