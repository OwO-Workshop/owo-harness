//! Shared real-origin ticket.sh test fixture for `integration.rs` and `ctl_integration.rs`.

use std::error::Error;
use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::Arc;

use owo_harness_mcp::error::HarnessError;
use owo_harness_mcp::runner::{CommandOutput, CommandRequest, CommandRunner};

pub struct IsolatedTicketRunner {
    work_dir: PathBuf,
    path_env: String,
    bare_origin: PathBuf,
    actor: String,
    fixture_dir: PathBuf,
    fake_log: PathBuf,
}

impl CommandRunner for IsolatedTicketRunner {
    fn run(&self, req: &CommandRequest) -> Result<CommandOutput, HarnessError> {
        let out = Command::new(&req.program)
            .args(&req.args)
            .current_dir(&self.work_dir)
            .env("PATH", &self.path_env)
            .env("OWO_HOME", &req.owo_home)
            .env("OWO_CONFIG_DIR", &req.config_dir)
            .env("OWO_CLAIM_REMOTE", &self.bare_origin)
            .env("OWO_ACTOR", &self.actor)
            .env("FIXTURE", &self.fixture_dir)
            .env("FAKE_LOG", &self.fake_log)
            .env_remove("OWO_ACTOR_TYPE")
            .env_remove("OWO_CLAIM_TTL")
            .env_remove("GIT_DIR")
            .env_remove("GIT_WORK_TREE")
            .output()
            .map_err(|e| HarnessError::unavailable(format!("spawn failed: {e}")))?;
        Ok(CommandOutput {
            ok: out.status.success(),
            exit_code: out.status.code(),
            stdout: String::from_utf8_lossy(&out.stdout).into_owned(),
            stderr: String::from_utf8_lossy(&out.stderr).into_owned(),
        })
    }
}

pub struct RealTicketFixture {
    pub bare: PathBuf,
    pub fixture_dir: PathBuf,
    pub fake_log: PathBuf,
    pub runner: Arc<IsolatedTicketRunner>,
}

fn run_git_stdout(
    bare: &Path,
    args: &[&str],
    extra_env: &[(&str, &str)],
) -> Result<String, Box<dyn Error>> {
    let mut cmd = Command::new("git");
    cmd.args(["--git-dir"]).arg(bare).args(args);
    for (k, v) in extra_env {
        cmd.env(k, v);
    }
    let out = cmd.output()?;
    if !out.status.success() {
        return Err(format!(
            "git {:?} failed (status {:?}): {}",
            args,
            out.status.code(),
            String::from_utf8_lossy(&out.stderr)
        )
        .into());
    }
    Ok(String::from_utf8(out.stdout)?)
}

pub fn seed_claim_ref(bare: &Path, issue: u64, payload: &str) -> Result<String, Box<dyn Error>> {
    let tree = run_git_stdout(bare, &["hash-object", "-t", "tree", "-w", "/dev/null"], &[])?;
    let oid = run_git_stdout(
        bare,
        &["commit-tree", tree.trim(), "-m", payload],
        &[
            ("GIT_AUTHOR_NAME", "owo-ticket"),
            ("GIT_AUTHOR_EMAIL", "owo-ticket@localhost"),
            ("GIT_COMMITTER_NAME", "owo-ticket"),
            ("GIT_COMMITTER_EMAIL", "owo-ticket@localhost"),
        ],
    )?;
    let oid_trim = oid.trim().to_string();
    let ref_name = format!("refs/owo/claims/{issue}");
    run_git_stdout(bare, &["update-ref", &ref_name, &oid_trim], &[])?;
    Ok(oid_trim)
}

pub fn list_claim_refs(bare: &Path) -> Result<String, Box<dyn Error>> {
    run_git_stdout(
        bare,
        &["for-each-ref", "--format=%(refname) %(objectname)", "refs/owo/claims"],
        &[],
    )
}

pub fn setup_real_ticket_fixture(
    root: &Path,
    owo_home: &Path,
) -> Result<RealTicketFixture, Box<dyn Error>> {
    let ticket_src = Path::new(env!("CARGO_MANIFEST_DIR")).join("../ticket");
    let ticket_dst = owo_home.join("harness/tools/ticket");
    fs::create_dir_all(&ticket_dst)?;
    for name in ["ticket.sh", "ownership.py"] {
        fs::copy(ticket_src.join(name), ticket_dst.join(name))?;
    }
    fs::set_permissions(ticket_dst.join("ticket.sh"), fs::Permissions::from_mode(0o700))?;

    let bare = root.join("bare/origin.git");
    let work = root.join("work");
    let bin_dir = root.join("bin");
    let fixture_dir = root.join("fixture");
    let fake_log = root.join("gh.log");
    fs::create_dir_all(&bare)?;
    fs::create_dir_all(&work)?;
    fs::create_dir_all(&bin_dir)?;
    fs::create_dir_all(&fixture_dir)?;
    fs::write(&fake_log, "")?;

    let init = Command::new("git").args(["init", "--bare", "-q"]).arg(&bare).output()?;
    if !init.status.success() {
        return Err(format!(
            "git init --bare failed: {}",
            String::from_utf8_lossy(&init.stderr)
        )
        .into());
    }

    seed_claim_ref(
        &bare,
        78,
        r#"{"v":1,"issue":78,"actor":"bot-a@host/00000001","actor_type":"agent","driver":null,"lease_epoch":1,"branch":"main","claimed_at":"2026-12-01T00:00:00Z","expires_at":"2099-01-01T00:00:00Z","gh_user":"me"}"#,
    )?;
    seed_claim_ref(
        &bare,
        99,
        r#"{"v":1,"issue":99,"actor":"old@host/00000099","actor_type":"agent","driver":null,"lease_epoch":1,"branch":"main","claimed_at":"2026-12-01T00:00:00Z","expires_at":"2099-01-01T00:00:00Z","gh_user":"me"}"#,
    )?;

    fs::write(
        fixture_dir.join("open_issues.json"),
        r#"[[{"number":78,"state":"open","title":"Open mine","html_url":"https://github.com/o/r/issues/78","user":{"login":"me"},"assignees":[{"login":"me"}],"labels":[]},{"number":80,"state":"open","title":"Open other","html_url":"https://github.com/o/r/issues/80","user":{"login":"other"},"assignees":[],"labels":[]}]]"#,
    )?;
    fs::write(
        fixture_dir.join("review_owed.json"),
        r#"[[{"number":90,"state":"closed","title":"Review mine","html_url":"https://github.com/o/r/issues/90","user":{"login":"me"},"assignees":[{"login":"me"}],"labels":[{"name":"ready-for-human"}],"closed_at":"2026-12-05T12:00:00Z"}],[{"number":91,"state":"closed","title":"Review other","html_url":"https://github.com/o/r/issues/91","user":{"login":"other"},"assignees":[],"labels":[{"name":"ready-for-human"}],"closed_at":"2026-12-06T12:00:00Z"},{"number":92,"state":"closed","title":"Closed PR","html_url":"https://github.com/o/r/pull/92","user":{"login":"me"},"assignees":[],"labels":[{"name":"ready-for-human"}],"closed_at":"2026-12-06T13:00:00Z","pull_request":{}}]]"#,
    )?;
    let gh_stub = bin_dir.join("gh");
    fs::write(
        &gh_stub,
        r#"#!/bin/sh
echo "$*" >> "$FAKE_LOG"
case "$*" in
  "api user") printf '{"login":"me"}\n' ;;
  *"issues?state=open&per_page=100"*"--paginate --slurp"*) cat "$FIXTURE/open_issues.json" ;;
  *"issues?state=closed&labels=ready-for-human&per_page=100"*"--paginate --slurp"*)
    if [ -f "$FIXTURE/fail_review_owed" ]; then echo "mock closed API failed" >&2; exit 1; fi
    if [ -f "$FIXTURE/zero_review_owed" ]; then printf '[[]]\n'; exit 0; fi
    cat "$FIXTURE/review_owed.json" ;;
  "api repos/"*"/issues/99")
    printf '{"number":99,"state":"closed","title":"Closed 99","html_url":"https://github.com/o/r/issues/99","user":{"login":"me"},"assignees":[{"login":"me"}],"labels":[]}\n' ;;
  "api repos/"*"/issues/"*)
    num=$(printf '%s' "$*" | awk -F/ '{print $NF}')
    printf '{"number":%s,"state":"open","title":"Open %s","html_url":"https://github.com/o/r/issues/%s","user":{"login":"me"},"assignees":[{"login":"me"}],"labels":[]}\n' "$num" "$num" "$num" ;;
  *) echo "unexpected gh: $*" >&2; exit 1 ;;
esac
"#,
    )?;
    fs::set_permissions(&gh_stub, fs::Permissions::from_mode(0o700))?;

    let base_path = std::env::var("PATH").unwrap_or_else(|_| "/usr/bin:/bin".to_string());
    let runner = Arc::new(IsolatedTicketRunner {
        work_dir: work,
        path_env: format!("{}:{base_path}", bin_dir.display()),
        bare_origin: bare.clone(),
        actor: "viewer@host/00000009".to_string(),
        fixture_dir: fixture_dir.clone(),
        fake_log: fake_log.clone(),
    });
    Ok(RealTicketFixture {
        bare,
        fixture_dir,
        fake_log,
        runner,
    })
}
