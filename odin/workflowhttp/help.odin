package workflowhttp

HELP_TEXT :: `Run a standalone workflow whose agent steps are HTTP provider turns.

Usage:
  noko workflow run --authorize-launch --http PROVIDER --grant-provider PROVIDER
    --model ID --grant-model ID --endpoint BASE --grant-endpoint BASE
    --credential-fd FD [--revoke-fd FD] [--max-steps N] [--deadline-ms N]
    [--usage] FILE

Options:
  --authorize-launch  required; allows the agent steps of FILE to send
  --http PROVIDER     cursor-api, openai, anthropic, gemini or openrouter
  --grant-provider P  must name the same PROVIDER
  --model ID          the model of every agent step; --grant-model must repeat it
  --endpoint BASE     the exact provider base; --grant-endpoint must repeat it
  --credential-fd FD  private pipe with the key, read once to its end (FD 3 to 65535)
  --revoke-fd FD      private pipe; data or its closure stops the run
  --max-steps N       1 to 256 (default 256)
  --deadline-ms N     1 to 86399000 (default 300000)
  --usage             one usage line on standard error before the answer

Provider bases:
  cursor-api  https://api.cursor.com/v0
  openai      https://api.openai.com/v1
  anthropic   https://api.anthropic.com/v1
  gemini      https://generativelanguage.googleapis.com/v1beta
  openrouter  https://openrouter.ai/api/v1

Each agent step sends at most one request and never retries. The provider may
charge for it. One run sends at most 64 requests, two at a time. Agent steps
have no tools and cannot read local files. Options come before FILE.
Exit status: 0 answer, 1 failed or denied, 2 usage or an unusable key,
124 deadline, 130 cancelled.
`
