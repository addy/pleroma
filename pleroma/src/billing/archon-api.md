## API billing
- For a Claude Familiar, billing "api" runs it headless on the user's API key, within a monthly budget (pleroma_whoami shows what's left). Pleroma moves it to the subscription, in the same conversation, when the budget runs out or the API refuses.
- An API Familiar can't ask for permission: an action that needs a prompt is denied. When one is blocked on a denied action, pause it and resume it with billing "subscription".
