/// Canonical Tilde agent skill body sent in MCP initialize instructions and installed to harnesses.
pub const TILDE_SKILL_BODY: &str = r#"# Tilde

1. First action: call `start_annotation` from the `tilde` MCP server. Do not read files, run commands or explain first.
2. Pass `url` only if the user gave one or it is already known in this conversation, such as a dev server you started. Never search for one.
3. While the result says that the user is still annotating, call `wait_for_annotation` with the `session_id` and `wait_seconds` 600. Write nothing between calls.
4. When the feedback arrives, quote each annotation briefly (target and comment), then act on it. If a comment is a question or is unclear, answer or ask first.
5. If the user cancelled, stop. If the `tilde` tools are missing or cannot be reached, say in one line that the user must open Tilde.

Each annotation has a close-up (primary) and a context image (secondary); look at the context image only if the close-up is not enough. Feedback the user sent earlier is in the resource `tilde://feedback/latest`.
"#;

pub fn tilde_skill_markdown(name: &str, checksum: &str) -> String {
    format!(
        "---\nname: {name}\ndescription: Get visual feedback from the user with Tilde. Use when the user starts this skill or asks to annotate with Tilde.\ndisable-model-invocation: true\nmetadata:\n  tilde-checksum: {checksum}\n---\n\n{TILDE_SKILL_BODY}"
    )
}

pub fn tilde_command_toml(checksum: &str) -> String {
    format!(
        "# Written by Tilde. tilde-checksum: {checksum}\ndescription = \"Get visual feedback from the user with Tilde.\"\nprompt = \"\"\"\n{TILDE_SKILL_BODY}\"\"\"\n"
    )
}
