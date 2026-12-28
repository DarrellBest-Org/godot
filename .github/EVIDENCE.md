# Submitting evidence

Append this record as a comment on the existing [work issue](https://github.com/DarrellBest-Org/godot/issues).
Link the comment in the pull request. Use a fresh comment for a retest or correction so earlier results remain visible.
Distinguish your own checks from results supplied by a contributor.

```markdown
### Evidence · YYYY-MM-DD HH:MM UTC · contributor
- Issue and PR links, scope and acceptance criterion
- Target branch and base SHA, tested head SHA, merged tree or build identifier
- OS, hardware, renderer, quality settings, tool and dependency versions
- Reproduction steps, commands, inputs, seeds and relevant settings
- Baseline and candidate results with units, limits, pass/fail counts and skipped checks
- Durable links to artifacts at that revision
- Failures, untested cases, remaining risks and the next responsible person or issue
```

For engine builds, include the exact source commit, build flags, workflow or build log, artifact names and smoke result.
For platform changes, identify the Godot binary, test scene, import state and relevant CLI or MCP checks.
Use matching before and after views for visual changes, video for motion, and measured cost on named hardware
for performance claims. Include measurements and a listening sample for audio. For documentation, show
the link, template and consistency checks you ran. Explain any inapplicable fields.

Upload evidence or use stable, revision-specific links accessible to the reviewers. Replace expiring links
before they lapse. A local path alone is insufficient. Remove personal data and secrets.
Only publish material cleared for this public repository.

After review, append the decision, review link, fixes and retest. After merge, add the merge SHA, target,
verification and any remaining work. Release the claim explicitly. Keep unresolved checks visible.
