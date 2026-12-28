use chrono::Utc;
use rand::Rng;
use serde::{Deserialize, Serialize};
use std::collections::HashMap;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PendingAction {
    pub confirm_id: String,
    pub kind: String, // "create_task" | "create_note" | "draft_mail"
    pub summary: String,
    pub payload: serde_json::Value,
    pub created_at: String,
}

#[derive(Debug, Clone, Serialize)]
pub struct AssistantReply {
    pub reply: String,
    pub action: Option<serde_json::Value>,
    pub pending_confirmation: Option<PendingAction>,
    /// Nothing built in understood the query.
    #[serde(skip)]
    pub unanswered: bool,
}

pub struct AssistantEngine {
    pending: HashMap<String, PendingAction>,
}

impl AssistantEngine {
    pub fn new() -> Self {
        Self {
            pending: HashMap::new(),
        }
    }

    pub fn handle_query(&mut self, raw: &str) -> AssistantReply {
        let q = raw.trim();
        let lower = q.to_lowercase();

        // 1. Direct math or unit conversion
        if let Some(expr) = lower
            .strip_prefix("calc ")
            .or_else(|| lower.strip_prefix("calculate "))
            .or_else(|| lower.strip_prefix("convert "))
        {
            return match crate::calc::evaluate(expr) {
                Ok(r) => AssistantReply {
                    reply: format!("{} = {}", r.expression, r.formatted),
                    action: Some(serde_json::json!({"type": "calc_result", "result": r})),
                    pending_confirmation: None,
                    unanswered: false,
                },
                Err(e) => AssistantReply {
                    reply: format!("Could not evaluate '{}': {}", expr, e),
                    action: None,
                    pending_confirmation: None,
                    unanswered: false,
                },
            };
        }

        // 2. Workspace switching ("switch to workspace 3" / "desktop 2")
        for prefix in ["switch to workspace ", "workspace ", "desktop ", "switch to desktop "] {
            if let Some(rest) = lower.strip_prefix(prefix) {
                if let Ok(idx) = rest.trim().parse::<u8>() {
                    if (1..=8).contains(&idx) {
                        return AssistantReply {
                            reply: format!("Switching to Workspace {}.", idx),
                            action: Some(serde_json::json!({"type": "switch_workspace", "index": idx})),
                            pending_confirmation: None,
                            unanswered: false,
                        };
                    }
                }
            }
        }

        // 3. Open built-in app ("open files", "open tasks", "open terminal", etc.)
        if let Some(target) = lower.strip_prefix("open ").or_else(|| lower.strip_prefix("launch ")) {
            let app = target.trim();
            return AssistantReply {
                reply: format!("Opening {}.", app),
                action: Some(serde_json::json!({"type": "open_app", "app": app})),
                pending_confirmation: None,
                unanswered: false,
            };
        }

        // 4. Find / search files
        if let Some(term) = lower.strip_prefix("find ").or_else(|| lower.strip_prefix("search ")) {
            return AssistantReply {
                reply: format!("Searching workspace for '{}'.", term.trim()),
                action: Some(serde_json::json!({"type": "search", "query": term.trim()})),
                pending_confirmation: None,
                unanswered: false,
            };
        }

        // 5. Theme / Night light toggle
        if lower.contains("night light") || lower.contains("night shift") {
            return AssistantReply {
                reply: "Toggling Night Light.".to_string(),
                action: Some(serde_json::json!({"type": "toggle_night_light"})),
                pending_confirmation: None,
                unanswered: false,
            };
        }
        if lower.contains("dark mode") || lower.contains("light mode") || lower.contains("switch theme") {
            return AssistantReply {
                reply: "Cycling Emacs OS theme.".to_string(),
                action: Some(serde_json::json!({"type": "cycle_theme"})),
                pending_confirmation: None,
                unanswered: false,
            };
        }

        // 6. Write actions ALWAYS require explicit Preview & Confirm (never mutate silently).
        for prefix in ["remind me to ", "add task ", "create task ", "todo "] {
            if let Some(rest) = lower.strip_prefix(prefix) {
                let title = q[q.len() - rest.len()..].trim().to_string();
                let confirm = self.stage_confirmation(
                    "create_task",
                    format!("Add the task \"{}\"", title),
                    serde_json::json!({"title": title, "bucket": "Inbox", "priority": "normal"}),
                );
                return AssistantReply {
                    reply: format!(
                        "Shall I add the task \"{}\"?",
                        confirm.payload["title"].as_str().unwrap_or("")
                    ),
                    action: None,
                    pending_confirmation: Some(confirm),
                    unanswered: false,
                };
            }
        }

        if let Some(rest) = lower.strip_prefix("draft mail ").or_else(|| lower.strip_prefix("draft email ")) {
            let subject = q[q.len() - rest.len()..].trim().to_string();
            let confirm = self.stage_confirmation(
                "draft_mail",
                format!("Write a mail about \"{}\"", subject),
                serde_json::json!({"subject": subject}),
            );
            return AssistantReply {
                reply: format!(
                    "Shall I open a new mail with the subject \"{}\"?",
                    subject
                ),
                action: None,
                pending_confirmation: Some(confirm),
                unanswered: false,
            };
        }

        // 7. Fallback: try direct math evaluation if the input looks mathematical.
        if let Ok(r) = crate::calc::evaluate(q) {
            return AssistantReply {
                reply: format!("{} = {}", r.expression, r.formatted),
                action: Some(serde_json::json!({"type": "calc_result", "result": r})),
                pending_confirmation: None,
                unanswered: false,
            };
        }

        AssistantReply {
            reply: "I can open apps, find files, calculate and convert units, add tasks and draft mail. Try: open files, find report, add task Call Anna, 12.5 A/dm2 to mA/cm2.".to_string(),
            action: None,
            pending_confirmation: None,
            unanswered: true,
        }
    }

    pub fn take_confirmation(&mut self, confirm_id: &str) -> Result<PendingAction, String> {
        self.pending
            .remove(confirm_id)
            .ok_or_else(|| format!("Unknown or already-consumed confirmation id '{}'", confirm_id))
    }

    fn stage_confirmation(&mut self, kind: &str, summary: String, payload: serde_json::Value) -> PendingAction {
        let mut rng = rand::thread_rng();
        let id = format!("cfm-{:08x}", rng.gen::<u32>());
        let action = PendingAction {
            confirm_id: id.clone(),
            kind: kind.to_string(),
            summary,
            payload,
            created_at: Utc::now().to_rfc3339(),
        };
        self.pending.insert(id, action.clone());
        action
    }
}

/// Ask the language model that `EMACS_OS_LLM_URL` points to, if there is one.
pub fn ask_model(query: &str) -> Option<AssistantReply> {
    let url = std::env::var("EMACS_OS_LLM_URL").ok().filter(|u| !u.trim().is_empty())?;
    Some(AssistantReply {
        reply: query_local_llm(&url, query).unwrap_or_else(|e| format!("The language model did not answer: {}", e)),
        action: None,
        pending_confirmation: None,
        unanswered: false,
    })
}

fn query_local_llm(base_url: &str, prompt: &str) -> Result<String, String> {
    let endpoint = format!("{}/v1/chat/completions", base_url.trim_end_matches('/'));
    let model = std::env::var("EMACS_OS_LLM_MODEL").unwrap_or_else(|_| "default".to_string());
    let body = serde_json::json!({
        "model": model,
        "messages": [
            {"role": "system", "content": "You are a concise, helpful workspace assistant inside Emacs OS."},
            {"role": "user", "content": prompt}
        ],
        "max_tokens": 256
    });
    let mut req = ureq::post(&endpoint).timeout(std::time::Duration::from_secs(15));
    if let Ok(key) = std::env::var("EMACS_OS_LLM_API_KEY") {
        if !key.trim().is_empty() {
            req = req.set("Authorization", &format!("Bearer {}", key.trim()));
        }
    }
    let resp = req.send_json(body).map_err(|e| e.to_string())?;
    let v: serde_json::Value = resp.into_json().map_err(|e| e.to_string())?;
    v["choices"][0]["message"]["content"]
        .as_str()
        .map(|s| s.trim().to_string())
        .ok_or_else(|| "Empty LLM response".to_string())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_preview_before_write_gate() {
        let mut eng = AssistantEngine::new();
        let reply = eng.handle_query("add task Finish unit tests");
        assert!(reply.action.is_none());
        let pending = reply.pending_confirmation.expect("write action must require confirmation");
        assert_eq!(pending.kind, "create_task");
        let taken = eng.take_confirmation(&pending.confirm_id).unwrap();
        assert_eq!(taken.payload["title"], "Finish unit tests");
        // Replay rejected
        assert!(eng.take_confirmation(&pending.confirm_id).is_err());
    }
}
