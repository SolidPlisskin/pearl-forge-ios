# Session notes: video pearls, avatars, and the Galaxy Tab

**Written:** Sunday, November 1, 2026, 9:39 AM CST
**Session ran:** October 27 – November 1, 2026

---

## What you asked for

Set up your ElevenLabs avatar, connect it to HeyGen for a live video avatar of yourself, have it capture video, and bring all of that into Pearl Forge.

When I asked what "capture video" meant, you chose **video pearls**: turning a pearl into a video of your avatar speaking it.

---

## What we found out

**Your character is an ElevenLabs Avatar.**
- You first called it "Characters." You confirmed it's the **Avatars** feature in ElevenCreative, made from five photos: full body, smiling, neutral, and several angles of your face and the back of your head.
- Avatars makes pre-recorded talking videos on the ElevenLabs website.
- **Avatars has no API yet.** ElevenLabs says one is planned, but for now an app can't use your Avatar directly.

**ElevenLabs can still make avatar videos from an app, by a different route.**
- Its video tools include a lip-sync model called **Creatify Aurora**. It takes one picture plus an audio clip and returns a video of the picture speaking.
- **Apps can only use it on the Pro plan or higher.** You're on Creator or lower, so app-made videos are blocked until you upgrade.
- ElevenLabs doesn't publish a price for these videos.

**HeyGen's live avatar is a separate product and account.**
- It's called **LiveAvatar** (app.liveavatar.com). It needs its own subscription, separate from your HeyGen and ElevenLabs plans.
- An avatar of **you** needs the paid "Essential" plan. It's made from a photo or a continuous 2-minute video, and you must give consent live on your webcam.
- **Your ElevenLabs Avatar can't be moved to HeyGen.** HeyGen needs its own copy of the face.
- **Your voice can carry over.** An ElevenLabs voice agent can do the talking while HeyGen shows the face (ElevenLabs publishes a guide for this).
- HeyGen has no iPhone or Android toolkit, only a web link that can be shown inside the app.
- Billing is per minute, on both the HeyGen and ElevenLabs sides.

---

## What was built

### iPhone app: video pearls (done, tested in the simulator)

Every pearl now has an **"As a video"** section:

| Button | What it does | Works on your plan? |
|---|---|---|
| **Add video from Photos / Files** | Attaches a video you made in ElevenLabs Avatars to the pearl. **Share audio** sends ElevenLabs the pearl's speech. | ✅ Yes |
| **Play video / Share video** | Plays the pearl's video full screen, or shares it. | ✅ Yes |
| **Make video** | Sends your avatar picture and the pearl's audio to ElevenLabs and saves the video it returns. | ❌ Needs Pro (greyed out until then) |
| **Collect your video** | Picks up a video that was still being made when you left the app. | Needs Pro |
| **Remove video** | Deletes the pearl's video. Its audio and text stay. | ✅ Yes |

There's also a new **Settings › Video avatar** spot for choosing a picture of your avatar, which Make video uses.

**Make video, in more detail:**
- It asks before spending anything and shows an estimate.
- It measures the credits each video uses, so later estimates get more accurate.
- It warns that a video takes a few minutes.

**What was tested in the iPhone simulator:**
- Adding a video from Photos, playing it, and removing it. The right files were saved and deleted each time.
- Choosing an avatar picture in Settings.
- The Make video confirmation and its error message, using a fake key that ElevenLabs refused.

**Not yet tested:** a real video made by ElevenLabs. That needs your real key, your avatar picture, and the Pro plan.

**Not yet on your iPhone:** your phone wasn't plugged in. The Apple install also expired around October 31, so plug the phone in to reinstall.

**Caveat:** since ElevenLabs doesn't let apps use your Avatar directly, Make video animates a still picture of it. The most faithful videos come from making them in ElevenLabs and using Add video.

The work is saved and backed up to your private GitHub copy of the iPhone app.

### Galaxy Tab: Pearl Forge installed wirelessly (done)

- Pearl Forge was installed over Wi‑Fi using **Wireless debugging**, and it opened on the tablet.
- The Mac and the tablet are now paired. For future updates, turn **Wireless debugging** back on (Settings › Developer options) and say so. No new code is needed.
- **Still to do on the tablet:** add your ElevenLabs key and choose your voice in Settings, then add your AI key in the AI tab.
- The tablet keeps its own History, so iPhone recordings don't appear there.
- **Video pearls haven't been added to the tablet app yet.** It reads iPhone-made files without problems.

---

## Next steps

1. **Start a fresh session** so the new **ElevenLabs connector** and **Claude Academy** show up. Neither was visible in this session, because connectors attach when a session starts.
2. **Plug in your iPhone** to install the version with video pearls. The old install has expired.
3. **Try Add video:** make a short avatar video in ElevenLabs Avatars, save it to Photos, and add it to a pearl.
4. **Decide on Pro** if you want one-tap Make video. Then try a short pearl first to measure the cost.
5. **Live avatar (HeyGen):**
   - Choose the face: your ElevenLabs avatar image, or a 2-minute video of yourself.
   - Sign up for LiveAvatar (Essential plan for a custom avatar).
   - Then set up the ElevenLabs voice agent and add a live-avatar screen to Pearl Forge.
6. **Optional:** add video pearls to the Galaxy Tab app.

---

## Sources

- [ElevenLabs Avatars docs](https://elevenlabs.io/docs/overview/capabilities/image-video/avatars)
- [ElevenLabs Image & Video API quickstart](https://elevenlabs.io/docs/eleven-api/guides/cookbooks/image-and-video)
- [ElevenLabs video generation API](https://elevenlabs.io/docs/api-reference/flows/video/create)
- [ElevenLabs + LiveAvatar guide](https://elevenlabs.io/docs/eleven-agents/guides/integrations/live-avatar)
- [LiveAvatar FAQ](https://help.heygen.com/en/articles/12758866-liveavatar-faq)
- [LiveAvatar docs](https://docs.liveavatar.com)
