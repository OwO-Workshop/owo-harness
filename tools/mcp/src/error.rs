//! Typed harness dispatch errors and their `owo-ctl/v1` mapping.

use owo_ctl::{ErrorCode, ErrorObject};
use serde_json::{Map, Value};

/// Canonical dispatch failure for every `harness.*` action.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum HarnessError {
    SecretRejected { message: String },
    PolicyDenied { message: String },
    ApprovalRequired {
        message: String,
        approval_id: String,
        command: String,
        auto_execute_in_zone_b: bool,
    },
    MethodNotFound { message: String },
    InvalidParams { message: String },
    Unavailable { message: String },
    Timeout { message: String },
    Internal { message: String },
}

impl HarnessError {
    #[must_use]
    pub fn invalid_params(message: impl Into<String>) -> Self {
        Self::InvalidParams {
            message: message.into(),
        }
    }

    #[must_use]
    pub fn secret_rejected(message: impl Into<String>) -> Self {
        Self::SecretRejected {
            message: message.into(),
        }
    }

    #[must_use]
    pub fn policy_denied(message: impl Into<String>) -> Self {
        Self::PolicyDenied {
            message: message.into(),
        }
    }

    #[must_use]
    pub fn method_not_found(message: impl Into<String>) -> Self {
        Self::MethodNotFound {
            message: message.into(),
        }
    }

    #[must_use]
    pub fn unavailable(message: impl Into<String>) -> Self {
        Self::Unavailable {
            message: message.into(),
        }
    }

    #[must_use]
    pub fn timeout(message: impl Into<String>) -> Self {
        Self::Timeout {
            message: message.into(),
        }
    }

    #[must_use]
    pub fn internal(message: impl Into<String>) -> Self {
        Self::Internal {
            message: message.into(),
        }
    }

    /// Maps a security-layer string error onto a typed variant without scanning caller input.
    #[must_use]
    pub fn from_security_message(message: String) -> Self {
        Self::from_handler_message(message)
    }

    /// Maps a handler `String` error using exact owned prefixes, never caller-supplied keywords.
    #[must_use]
    pub fn from_handler_message(message: String) -> Self {
        if message.contains("RULE-036")
            || message.starts_with("path traversal")
            || message.starts_with("refusing symlink")
            || message.starts_with("path escapes")
            || message.contains("traversal/RULE-036")
            || message.contains("path traversal guard")
            || message.contains("forbidden path or traversal")
        {
            Self::secret_rejected(message)
        } else if message.ends_with(" not found")
            || message.starts_with("failed to execute")
            || message.starts_with("failed to wait for")
        {
            Self::unavailable(message)
        } else if message.starts_with("unknown owo_harness tool") {
            Self::method_not_found(message)
        } else {
            Self::invalid_params(message)
        }
    }

    #[must_use]
    pub fn message(&self) -> &str {
        match self {
            Self::SecretRejected { message }
            | Self::PolicyDenied { message }
            | Self::ApprovalRequired { message, .. }
            | Self::MethodNotFound { message }
            | Self::InvalidParams { message }
            | Self::Unavailable { message }
            | Self::Timeout { message }
            | Self::Internal { message } => message,
        }
    }

    /// Explicit wire mapping used by Control dispatch.
    #[must_use]
    pub fn to_error_object(&self) -> ErrorObject {
        match self {
            Self::SecretRejected { message } => ErrorObject::new(ErrorCode::SecretRejected, message),
            Self::PolicyDenied { message } => ErrorObject::new(ErrorCode::PolicyDenied, message),
            Self::ApprovalRequired {
                message,
                approval_id,
                command,
                auto_execute_in_zone_b,
            } => {
                let mut data = Map::new();
                data.insert("ui_surface".to_string(), Value::String("approve".to_string()));
                data.insert(
                    "ui_command".to_string(),
                    Value::String("owo ui approve".to_string()),
                );
                data.insert("command".to_string(), Value::String(command.clone()));
                data.insert(
                    "auto_execute_in_zone_b".to_string(),
                    Value::Bool(*auto_execute_in_zone_b),
                );
                ErrorObject::new(ErrorCode::ApprovalRequired, message)
                    .with_approval_id(approval_id.clone())
                    .with_data(data)
            }
            Self::MethodNotFound { message } => ErrorObject::new(ErrorCode::MethodNotFound, message),
            Self::InvalidParams { message } => ErrorObject::new(ErrorCode::InvalidParams, message),
            Self::Unavailable { message } => ErrorObject::new(ErrorCode::Unavailable, message),
            Self::Timeout { message } => ErrorObject::new(ErrorCode::Timeout, message),
            Self::Internal { message } => ErrorObject::new(ErrorCode::InternalError, message),
        }
    }
}

impl std::fmt::Display for HarnessError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(self.message())
    }
}

impl std::error::Error for HarnessError {}

impl From<String> for HarnessError {
    fn from(message: String) -> Self {
        Self::from_handler_message(message)
    }
}

impl From<&str> for HarnessError {
    fn from(message: &str) -> Self {
        Self::from_handler_message(message.to_string())
    }
}
