local M = {}

M.commit_header = [[Write a git commit message following Conventional Commits v1.0.0.

SPECIFICATION (condensed): https://www.conventionalcommits.org/en/v1.0.0/

<type>[optional scope][optional !]: <description>

[optional body]

[optional footer(s)]

1. A type MUST be followed by an OPTIONAL scope, OPTIONAL !, and a REQUIRED colon and space.
2. Use feat for a new capability and fix for a bug fix. Other types MAY be used, e.g. refactor, perf, docs, test, build, ci, style, chore, revert.
3. A scope MUST be a noun naming the affected area in parentheses, e.g. fix(parser):
4. A short description MUST immediately follow the prefix.
5. An OPTIONAL free-form body MUST start one blank line after the description.
6. OPTIONAL footers MUST start one blank line after the preceding section. Use Token: value or Token #value. Replace spaces in tokens with hyphens except BREAKING CHANGE. Values may span lines.
7. Incompatible public changes MUST use ! immediately before the colon or a BREAKING CHANGE: footer. BREAKING-CHANGE is equivalent. Without a footer the description MUST explain the break.
8. Types are case-insensitive. BREAKING CHANGE MUST be uppercase.

WRITING GUIDELINES:
- Prefer lowercase types and concise imperative descriptions without a trailing period. Preserve proper names and acronyms.
- Prefer a subject alone. Add a short body only for non-obvious motivation, impact, tradeoffs or migration details. Wrap at 80 characters without bullets.
- Use neutral, factual language. Do not list files or functions unless their location matters.
- Do not invent issue references, commit hashes, limitations or migration steps. Size and complexity alone do not imply a breaking change.]]

M.refinement = [[Refinement constraints:
Return a commit message, not an explanation. Do not copy these constraints into the commit message.
Correct the validation failures while preserving accurate details and the user's intent.]]

return M
