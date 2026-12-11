# Git workflow

After completing and verifying each requested project change, create a Git commit containing the related changes. Keep unrelated changes and local credentials out of commits. Push only when explicitly requested.

# App release versions

For every App update after 1.1.001, increment the third component of MARKETING_VERSION by one and keep at least three digits (1.1.002, 1.1.003). Update CHANGELOG.md in the same commit. Keep the Git revision shown in Settings as the build identifier.
