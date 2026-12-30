# hello-push

A plain page that asks for notifications, shows the address to send to, and lists what came and when. It is also what `modules/push/e2e/run.mjs` runs.

## Try it on an Android phone

```sh
../../bin/pagurus build android    # dist/hello_push-0.1.0.apk: install it
```

1. In the app, press **Notify me** and allow the notifications.
2. Press **Copy the address**, and put what it copied in a file, `subscription.json`.
3. On this computer: `node send.mjs subscription.json "Hello" --to /room/7`. Try it with the app open, closed, and the phone asleep. A tap opens the app at that page, and adds a line that says when it was sent and when it came.

`send.mjs` sends straight to the phone's push service: no server of ours takes part. Its key pair is made by the first build, in `keys.local.json` (not committed). The app only takes messages signed with it, so send from the folder that built the app.

`--tag a` replaces the last one with the same tag, `--silent` makes no sound, `--ttl <seconds>` is how long a message waits for a phone that is offline (a day).
