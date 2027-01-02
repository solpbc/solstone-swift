# Changelog

All notable changes to the solstone app for iphone and ipad, including its embedded apple watch app, are listed here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/); this project adheres to
[Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [2.0.55 (211)] - 2027-01-02

### Changed

- on iphone and ipad, the "on this device" page no longer lets you drop something that's waiting to go into your journal, even if you haven't connected one yet. once it's in your journal, you can delete it there. you can still drop audio, location, screen video or an import if it won't go into your journal. on the app's "import" page, you can still remove or cancel a waiting import.

### Fixed

- on iphone and ipad, the pictures in the glow guide could still show the microphone on when microphone access was off, or the camera opening when camera access was off. now they show what's off.
- status could say "all caught up" while photos from your library were still waiting on this device. it now says "connected" while they wait.
- a folder photo your journal couldn't take could still count as waiting. the app now sets that copy aside.
- on iphone and ipad, status, the widgets, "on this device" and your watch's page could say everything was in your journal when you had just connected a new one and nothing from this device had gone into it. now they say "connected" or "nothing waiting to sync" until something goes in, and your watch's page says "quiet right now" until something from your watch goes in. if you connected before this update, you may see these words until the next thing goes in.
- on iphone and ipad, the app also no longer says you're "all caught up" while a folder or an Obsidian vault you paused still has something to send.
- on iphone and ipad, when a large file you shared stopped because your journal was out of room, "on this device" said it would try again about once a day, but it waited until you tapped "try now". now it does try again.
- on iphone and ipad, "on this device" could also say a large file you shared would try again by itself after its upload expired, was discarded in your journal or didn't arrive intact. it won't, so "on this device" no longer says that. tap "try now" to send it again.
- on apple watch, solstone could quit by itself after your iphone sent it something, and any audio that was on stopped and stayed off. this release fixes a cause of that.
- on iphone and ipad, the app could say "a glow couldn't be saved on this device" when it had been saved and was already on its way to your journal. part of a glow longer than five minutes could also take longer to reach your journal. both are fixed, and you'll still see the message if saving fails.
- on iphone and ipad, status, the widgets, "on this device", and your watch's page could say "all caught up" or keep showing syncing when something from this device, your apple watch, photos, screenshots, folders, or Obsidian couldn't go into your journal. they could also say "all caught up" while folders, screenshots, or calendar waited for you to finish setting them up again, while the app checked your Obsidian vault for a different journal, or while iCloud folder files you chose to include waited to download. now they say "connected" or "nothing waiting to sync" instead, and your watch's page says "quiet right now". if your journal turned away a folder file before this update, status can still say "all caught up". when you connect a different journal, what an earlier one couldn't take from photos, screenshots, and folders no longer counts against it.

## [2.0.54 (210)] - 2027-01-01

### Fixed

- on iphone and ipad, files dragged onto the journal while dashboard lock covers it are now ignored.
- on iphone and ipad, waiting calendar events and Obsidian notes in "on this device" showed a raw internal filename in the list, on their own page and in VoiceOver. now they show how many events or notes are waiting, and for Obsidian notes, that page lists the vault name when it's known.
- on iphone and ipad, if solstone quit while audio was on, Control Center could still say audio was on even after you opened the app again. now when you reopen solstone, the audio button shows it's off. until you open the app, both the lock screen and Control Center can still say audio is on after audio stops.
- on iphone and ipad, if you turned the camera off during a glow and then changed a glow setting, the camera could come back on in your next glow. now it stays off until you turn it on. a glow setting you change while a glow is open is now kept too.
- on iphone and ipad, if you dropped something from "on this device" and left the screen or closed the app within a few seconds, it wasn't dropped, and it went to your journal. it could also go while you still had time to undo. now it waits until that time is up, then it's dropped, even if you've left. if you're still on that screen and it had already reached your journal, the app tells you.
- on iphone and ipad, "on this device" offered to drop calendar events and Obsidian notes that were waiting, but they went to your journal anyway. now it doesn't offer that for them.
- on iphone and ipad, the diagnostics you copy or share could include the name of one of your folders or files. now they leave those names out.
- on iphone and ipad, a widget could say "unavailable" a minute after you left the app. now it keeps the last count for up to a day. the small and medium widgets show when it was counted.
- on iphone and ipad, a widget could keep asking you to confirm the mark after you disconnected your journal. now the app asks widgets to refresh as soon as you connect or disconnect a journal.
- on ipad, closing your first window could leave the other one saying you were connected after your journal went offline. a new window could say you were connected directly when you were using the relay. now the windows show the same connection and how long it's been open.
- on iphone and ipad, if you paused audio in the app, then turned it on and off in Control Center, the app could still say it was paused. now turning audio on ends the pause in every window.
- on iphone and ipad, an open tile could stop working after your journal reconnected. now you can keep using it without closing it and opening it again.
- on iphone and ipad, tapping a notification could end your glow. now the last notification or link you tap waits until you finish. starting another glow clears what was waiting. on iphone, a notification could open behind a tile. now the tile closes first.
- on iphone and ipad, if you skipped setup and followed a journal link, the page sometimes didn't open after you paired your journal. a tile link you opened during setup could still ask you to connect after you had paired.
- on apple watch, a long glow could lose your last few words, or your first few if you started just before midnight. now those words stay in your glow when the app splits it.
- on iphone and ipad, a move to a new device could get stuck if the app saved an incomplete reply from your journal. now it asks again. if your journal says the old pairing was removed, the app tells you how to pair again.
- on iphone and ipad, notifications could say they were on before your journal had accepted this device. now the app waits for that confirmation.
- on iphone and ipad, the glow guide could say your microphone or camera was on when access was off. now it shows what's off. it also shows where to tap to switch to the rear camera when you see both cameras.
- your iphone could show apple watch audio as off after 45 seconds without an update. now it waits 90 seconds.
- on iphone and ipad, if the app finished downloading your export but couldn't read it back or move it into place, it deleted the copy. now the downloaded copy stays in the folder you chose. choose the same folder when you try again and the app checks it before saving it.
- on iphone and ipad, if you had the dashboard lock on, pictures and PDFs in imported notes could leave you waiting even after you unlocked your dashboard. now they open.
- on iphone and ipad, when you picked or dropped more than 64 files at once in the imports view, the app left the rest out without telling you. now it lists each file it left out. if you leave the app during a large import from that view or from "add more", the app now asks for more time so your files can keep going into your journal.
- on iphone and ipad, the app could say "all caught up" while it still had a recording to check or a glow from your watch waiting to go to your journal. now, if the app can only count some of what's waiting, you'll see a number like "3+". if sync couldn't start when you opened the app, the app tries again on its own.
- on iphone and ipad, if you turned audio on while playing a recording in the app, pausing the recording or leaving its page cut the microphone off, and what was said after that was lost. it was easiest to run into on ipad, where the audio switch stays beside the recording. now the recording you're playing pauses when you turn audio on or open a glow in voice mode.
- on iphone and ipad, audio, location and screen video from the same few minutes are dropped together. now the app tells you what else will be dropped before you drop one.
- on apple watch, if your watch couldn't save part of what you said in a glow, for example because its storage was full, that part was lost, up to a minute each time. now your watch keeps what it has of that part and tries to save it again.
- on iphone and ipad, after seven and a half hours of audio, the lock screen said "audio ended" while audio was still on. now the lock screen card says "tap to see if audio is on", and the notification you get before that says "your lock screen card ends soon".
- on iphone and ipad, when the lock screen card closed after seven and a half hours, you lost the "stop audio" button. now if audio is still on, opening the app brings the card back. if you swiped the live card away, it stays away until audio starts again.
- on iphone and ipad, if pairing a new journal was cut short, that journal might never get the calendar events, Obsidian notes, screenshots, photos and files from before you paired it. now, for a journal you pair from this version on, the app finishes the job: your Obsidian notes go in by themselves, and the rest once you've set those sources up again.
- on iphone, if you changed phones, or reinstalled the app, while your Garmin watch still had audio to send, some of it could be lost. now the app waits for the oldest audio instead of skipping past it.
- on iphone and ipad, turning audio on from Control Center, Shortcuts or the Action button on iphone didn't work unless the app was already on screen. now the app opens first, and then audio comes on.
- on iphone and ipad, turning audio off from Control Center, Shortcuts or the Action button on iphone could close the app. now the app stays open.

## [2.0.53 (209)] - 2026-12-31

### Fixed

- on iphone and ipad, if the microphone was unavailable when one recording ended and the next began, the app could say audio had ended but keep taking in audio. now it stops, and the audio from before that still goes into your journal.
- on iphone and ipad, if you turned audio off just as one recording ended and the next began, the microphone could come back on. now it stays off.
- on iphone and ipad, if you paused or turned off location right after turning it on, it could come back on. now it stays off until you turn it on again.
- on iphone and ipad, location updates could resume after a pause or use a different detail level if part of your settings went missing. updates now wait for you to choose again.
- on iphone and ipad, switching a calendar off now stops its waiting events from going to your journal. before, some still went. what's already in your journal stays, and you can switch the calendar on again to bring in the rest.
- on iphone and ipad, something you removed from "on this device" could come back and go to your journal after the app restarted. now it stays removed. if the app can't remove it, it stays in the list so you can try again.
- on apple watch, if you say no to microphone access, tap the warning to see where to check your settings.
- on iphone and ipad, Safari setup showed a switch that looked on even when the extension was off. now you see the steps without that switch.
- on iphone and ipad, the button to connect your journal in settings fits at larger text sizes. the screenshots link and the audio setup instructions are easier to read in light mode.
- on apple watch, if the app closed just as a recording finished, that recording could stay on your watch and never go to your journal. now the app finds it the next time it opens, including ones left there before this update.
- on apple watch, if audio stopped partway through a long recording, the app could miss it and still say it was taking in audio. now it tells you audio stopped.
- on iphone and ipad, if you paired a journal while calendar events you'd chosen to bring in were still waiting, and then didn't go as far back when you set calendar up again, the older ones never reached your journal. now they wait, and go into the journal you paired once you've set calendar up for it.
- on iphone and ipad, if the app couldn't read waiting calendar events for a moment, some might never reach your journal. now it tries again.
- on iphone and ipad, if the app closed while audio was on and you paired a journal soon after, the screen where you confirm it didn't say that audio was still waiting on your device. now it tells you your waiting memories will go to that journal.
- on iphone and ipad, if the app closed while audio was on and you opened it again right away, the last stretch of audio could wait on your device until you left the app and came back. now it goes to your journal by itself, about five minutes later, if the app is still open.
- on iphone and ipad, if the app couldn't read a screen recording or its sound for a moment, it could remove it before it reached your journal. now the recording stays on your device, along with the audio and location from the same few minutes, and the app tries again.
- on iphone and ipad, a recording with nothing wrong with it could stay on your device and never reach your journal. now it goes.
- on iphone and ipad, if your device was low on storage, a file or note you shared or imported might never reach your journal. now it waits, and the app tries again.
- on iphone and ipad, if you turned audio on just as location was turning off, audio could get stuck while starting. now it starts.
- on iphone and ipad, with audio and location on, if the app couldn't save location as one recording ended and the next began, the next stretch of audio could replace the one before it. now both stretches are kept.

## [2.0.52 (208)] - 2026-12-30

### Added

- the solstone app on iphone, ipad and apple watch, and the solstone extension in Safari, now come in Vietnamese.
- the solstone app on iphone, ipad and apple watch, and the solstone extension in Safari, now come in Marathi.

### Changed

- on apple watch, the solstone app icon now uses the plain cream background instead of black, matching the icon on iphone and ipad in light mode.
- on iphone and ipad, if the system starts screen sharing but the solstone app can't confirm it, the screen tile now shows it needs attention sooner, and tiles on home that need attention stand out with a red tint, border and label. if you've left the app and notifications are on, the solstone app sends a notification after about ten seconds that opens the screen page.

### Fixed

- on apple watch, the solstone complication's one-line message could get cut off at the end. now it leaves out the name "solstone" when it needs the room, so more of the message fits.
- on iphone and ipad, checking a large Obsidian vault after moving or renaming many notes could be slow. those checks are now faster.
- on iphone and ipad, the solstone app did more work in the background than needed while audio was on. when you leave the app, it now lets go of a journal page it loaded ahead of time if you haven't opened it and cuts down on repeated connection checks.
- on iphone and ipad, home in the solstone app did extra work while idle or behind your journal. it now pauses while hidden and only updates when something on screen changes.
- on iphone, ipad and apple watch, in Burmese, numbers, dates, times, file sizes and running timers could show Myanmar digits instead of the 0-9 digits used in the surrounding text. they now use 0-9 digits.
- on iphone and ipad, in tile names and page titles, some letters in Vietnamese names and words, like the "Đ" in "Đặng", could show in a different typeface from the rest of the word. now the whole word matches.
- on iphone and ipad, checking folders you've added now writes much less to device storage when nothing has changed, and checking text files for transcripts does less work.
- on iphone and ipad, if checking your Obsidian vault failed, the app could retry every second while open. it now waits for the normal check interval before trying again.
- on iphone and ipad, in the round lock screen widget, the time under the number of items waiting could get cut off at the end. now it gets a little smaller when it needs the room, so more of it fits.
- on smaller iphones, the largest text sizes could cut off the time under a folder's name and the names of glow's scenes. now they take another line when they need it.

## [2.0.51 (207)] - 2026-12-29

### Changed

- on iphone and ipad, folders you add or already have now leave out software packages (toolkits, code libraries and build output) by default. the setup preview and folder page list what's left out, with a switch to bring them in. files from them that are already in your journal stay there.

### Fixed

- if the app closed unexpectedly on your apple watch, you could lose up to five minutes of audio. when you reopen the app, it now recovers the recording, though the last few seconds may be missing.
- on iphone and ipad, in Hindi, Telugu and Burmese, when something answered instead of your journal and didn't show a mark, the label under "what answered" could read awkwardly. it now reads naturally.
- when you copied an old document on your iphone or ipad into a folder you'd already turned on, it could show up years back in your journal.
- on iphone and ipad, in Hindi, Telugu and Burmese, a name or heading that takes two lines could have its lines touch. now there's room between them.
- on iphone and ipad, at the largest text sizes, some icons could cover the words beside them, and some button text and folder names didn't fit.
- on apple watch, the solstone card could cut off "the solstone app hasn't checked in", and in Hindi and Telugu it could then read as the opposite. now, when the full message doesn't fit, a shorter message with the same meaning shows instead.
- on apple watch, the solstone card could also cut off a message about a problem, such as "microphone access is required to take in audio", when recordings were waiting on your watch. now that message wraps onto more lines.

## [2.0.50 (206)] - 2026-12-28

### Changed

- on iphone and ipad, the app now gets the screen sharing sheet ready when you ask to share your screen. when the screen recorder tells the app it started, the time goes into the diagnostics you can copy or share.
- on iphone and ipad, home, status, "on this device" and widgets no longer show the "there's a gap in your journal" notice when something you shared doesn't reach your journal. the diagnostics you copy or share still include those details.

## [2.0.49 (205)] - 2026-12-28

### Changed

- on iphone, a closed iphone duo or a narrow ipad window, once your journal is updated, pulling down on the top bar closes only the dialog or photo you have open in your journal. pull down again to go home. the X always closes your journal.

### Fixed

- in a folder, renaming an older photo could bring it into your journal even if you chose to leave it out. a new photo with the old name could get skipped.
- if you cropped a screenshot in Photos while it was waiting to go to your journal, the uncropped version could still turn up there. the app now checks for edits first.
- while screenshots are coming in, the count now says "done" instead of "in your journal", because it also counted ones that couldn't come in.
- in Safari, what the solstone extension had just taken in from a page could be missing from your journal if you closed the tab or went to another page.
- after an update, when Safari doesn't allow any of the sites on your list, the solstone extension now says how to allow them.
- in the solstone extension in Safari, long site names now wrap in the note about what you're leaving out and in the question you see after an update.
- on apple watch, the solstone complication could cut off the line that says how many recordings are still on your watch or didn't reach your iphone. now it wraps onto a second line when there's room.
- in German, Italian, Japanese and Spanish, the steps for Safari now call its settings by the names Safari shows.
- on smaller iphones, the largest text size could cut off the labels for "your journal" and "dashboard lock" in settings. now the labels have the full width of the row.

## [2.0.48 (204)] - 2026-12-27

### Added

- the solstone app on iphone, ipad and apple watch, and the solstone extension in Safari, now come in Indonesian, Japanese and Korean.

### Changed

- on iphone, on a closed iphone duo and in a narrow ipad window, your journal now opens full screen. tap your journal's mark at the bottom of home, or swipe up from it. to go back home, tap the X or pull down on the top bar. you can also pull down on the page when it's scrolled to the top.

### Fixed

- when you add or remove a site in the solstone extension, long addresses now wrap in the confirmation so you can read the whole address without scrolling sideways.
- on iphone and ipad, if the app couldn't save your choice when you turned off a folder, your screenshots or Obsidian, it could come back on the next time the app started. now the app tells you it couldn't save, and tries again.
- on iphone and ipad, if you tapped "bring in older files" for a folder, then paused the folder before confirming, confirming turned it back on. now it stays paused, and the older files come in when you resume.
- on iphone and ipad, if the app couldn't read your choices for screenshots when it started, it could ask you to set screenshots up again, even if you'd turned them off, and no new ones came in until you did. now your choices come back once the app can read them. if the saved choices are damaged, you still have to set screenshots up again.
- on iphone and ipad, if the app couldn't read its list of your folders when it started, the list could stay empty until the next time it started, and folders you added meanwhile weren't saved. now your folders come back once the app can read the list. if the list is damaged, you still have to add them again, and now they're saved.
- on iphone and ipad, if the app was already checking a folder when you confirmed bringing in its older files, it looked as if that had worked, but they might not come in. now they do. if some are missing, bring in older files again.
- on iphone and ipad, if you turned screenshots off and on again and chose not to go back as far, older screenshots that were still waiting could go into your journal anyway. now the older ones stay out.
- on iphone and ipad, if your journal was offline or you had just opened the solstone app, a chat saved as a text file in a folder you've added could go into your journal as a note, or as a document if it was long. it could happen even with transcripts turned off, and even if you hadn't changed the chat. now each version follows your choice for transcripts.
- on iphone and ipad, with "choose photos with your journal" on for a folder, a photo could still go into your journal whole if it was already being prepared when you turned that on. now only its details go, unless your journal asks for the photo.
- on iphone and ipad, if some of a folder's photos were only in iCloud, or part of the folder couldn't be reached, when you turned on "choose photos with your journal", those older photos could later come into your journal as if they were new. if you turn it on now, your journal doesn't choose from them until you scan older photos.
- on iphone and ipad, when you undid an edit to a note in a folder you've added, put back an older copy, put back a note you had deleted, or edited a note around the time you renamed it, your journal could miss the change. it now gets the text that's in the file. if any of these already happened to a note, your next edit to it brings your journal up to date.
- on iphone and ipad, in a folder you've added, if you edited a picture before it had gone into your journal, or cut a long note short, that file could get stuck waiting and hold up other changes from your folders. now they go into your journal as usual.
- on iphone and ipad, in a folder you've added, if the solstone app found a file while your journal was offline, or when you had just opened the app, sometimes only its details went into your journal and what was in it never followed. now the file comes in whole once the app reaches your journal. if this already happened to a file, your next edit to it brings it in whole.
- on iphone and ipad, if you brought in the older files of a folder you'd already added, ones that were only in iCloud were counted but never came in. now they come in once they've downloaded. if some are missing, check that "download from iCloud" is on for the folder, then bring in older files again.
- if you allowed websites one at a time in Safari, an open page could still go into your journal after you turned the solstone extension off for that site. the extension now checks that Safari still allows the site first.
- in the solstone extension's popup in Safari, you can now remove local addresses such as localhost:5015. on a subdomain of a local site you left out, the popup now shows that it's left out too.
- after an update, the solstone extension could say it was on even when Safari no longer allowed any of the sites you'd added. it now shows that no new pages are going into your journal.
- on iphone and ipad, after Safari restarted or you connected your journal again, pages from the solstone extension could stop going into your journal for about 20 minutes, and then the same page could go in twice. now they keep going in, each page once.
- on iphone and ipad, if a screenshot couldn't come into your journal and you then deleted it from Photos, the app kept a copy that could still go into your journal later. now, when you delete one like that, the app removes its copy too.
- on iphone and ipad, when you first turned on screenshots, one you took while you were still choosing how far back to start could be missed. now it comes in the next time the app looks for new screenshots. to bring in one you missed, turn screenshots off and on again, and choose how far back to start so it's included.
- on iphone and ipad, if a screenshot couldn't come into your journal, "try again" could show it as waiting while nothing happened. now the app tries again when your journal is connected.
- on iphone and ipad, with dashboard lock on, a tile you'd opened could close while you were typing in it, and words you hadn't saved were lost. typing in a tile now counts as using it.
- on ipad and an open iphone duo, with dashboard lock on and a tile open beside home, your journal under the tile could lock and close it while you were using it. with your journal on 2.0.104 or later, touching or typing in the tile now counts as using your journal too.
- on ipad with two windows open and dashboard lock on, your journal could lock by itself in one window and close a tile you were using in the other. now the tile stays open.
- on iphone and ipad, with dashboard lock on, a tile could close while you were using a page of your journal that you'd opened from it. touching or typing on that page now counts as using the tile.
- on iphone and ipad, links, notes and group titles on the settings pages are now easier to read. on ipad, the icon next to "this device" is now an ipad instead of an iphone.
- on iphone and ipad, at accessibility text sizes, the two words in your journal's mark could be cut off, including when you check the mark to pair. now they can wrap onto a second line.
- after you paired your journal, the app could count a file as waiting to sync before its five-minute segment ended, or while its folder needed attention. now the "waiting to sync" count leaves those files out.
- the progress count for older files could stay on screen after the import finished. that message now clears.

## [2.0.47 (203)] - 2026-12-26

### Changed

- on ipad and an open iphone duo, where there's room for both, your journal now stays on the right, with home on the left. status, settings, a source's page and other pages you open from home come up on top of your journal, with an X to close them. your journal is still there underneath, as you left it.
- on ipad and an open iphone duo, a button at the end of home's top bar hides home, so your journal has the whole screen. the X at the top of your journal brings home back.
- on ipad and iphone duo, with your journal on 2.0.120 or later, turning, folding or resizing keeps the journal page you have open, with the words you've typed. while your journal stays on screen, those changes no longer ask you to unlock it again. where there's only room for one side, the app shows the side you used last.
- on a large iphone held on its side, home now has the whole screen, as it does when you hold it upright.
- on iphone and ipad, the message that says the app can't reach your journal is now larger and bolder, so it's easier to read.

### Fixed

- this is a security fix. on your iphone or ipad, another app could have received the key that opens the solstone app's connection to your journal, and used it to reach your journal with the same access you have. it could also have received anything that was on its way to your journal at that moment, such as audio, your location, a photo or file, or a setting you had just changed. that could happen when the app's connection to your journal dropped, or after the app had been in the background. your journal can't tell whether this ever happened. you can look in your journal's network and agents views for a device or agent you don't recognize, and unpair or disconnect it. that shows only devices and agents that were added, not what was read, changed or shared. the app now checks that the connection is still its own before anything from the app or your open journal page goes out on it. each connection also gets a new key, so an old one opens nothing.
- this is a security fix. on iphone and ipad, with your journal on 2.0.120 or later and the app's dashboard lock on, closing your journal while an invite to a shared space was still waiting to open didn't always lock it. anyone holding your unlocked iphone or ipad could have opened your journal again without unlocking it, within five minutes of you closing it, or longer if you'd set a longer lock time. your journal can't tell whether this happened. with the app's dashboard lock on, closing your journal now locks it.
- on iphone and ipad, the red indicator could come on without your screen reaching solstone. the app now tells you when it can't confirm that sharing started and how to try again.
- on iphone and ipad, with your journal on 2.0.120 or later, when your journal stopped answering for a while, such as when its computer went to sleep, the app loaded your journal page again once it was back, and words you'd typed there and not saved were lost. now the page you had open usually comes back as you left it.
- on iphone and ipad, a recording, photo or file that couldn't go to your journal the first time could stay waiting until something else got syncing going again, such as a new connection. the app now tries again by itself.
- on iphone and ipad, when your device's storage was full, the app could try the same upload over and over without a pause, and your other uploads could get stuck behind it. it now waits between tries, so the others get their turn. the one that couldn't go stays on your device, and the app tries it again by itself.
- on iphone and ipad, something still on its way to your journal, such as a recording or a file you shared, could say on its page that it couldn't go and that you could remove it from your device. it now says it's still on your device and that syncing continues by itself.
- on iphone and ipad, a file you shared could be in your journal, waiting for you to review it, while its page in the app said it couldn't go to your journal and that you could remove it from your device. the page now says it's ready to review, with a button to review it in your journal. if the waiting copy in your journal has expired, the page says so, and you can send the file again.
- on iphone, home now shows the message "there's a gap in your journal". before, in some languages, a "..." button took its place.
- on your watch, a problem message now shows in full. before, a long one could be cut off.
- on iphone and ipad, the home screen and lock screen widgets now make room for a longer status line. before, some lines were cut off, in English too.
- on iphone and ipad, with larger text, names in settings and in home's "running quietly" list no longer break in the middle of a word, unless the word is too long for its row.
- on iphone and ipad, with larger text, the steps for adding a site on the Safari page now show as a list, so their words no longer break in two.

## [2.0.46 (202)] - 2026-12-25

### Changed

- on iphone and ipad, with your journal on 2.0.120 or later, reopening your journal can now bring back the page you had open, as you left it, once the app reaches your journal. the page may still have to load again. if it does, it usually goes back to the same view and day, with your words back in the search box, but other text you hadn't saved is lost. once dashboard lock or a journal PIN has locked your journal, you may lose your place and your search too, and if the app has quit you do.
- on iphone and ipad, with your journal on 2.0.120 or later, the app can load the today view while you're on home, so it may already be there the first time you open your journal. the app tries at most once each time it starts, on wifi or cellular, and not in low power or low data mode, or on a personal hotspot. with a journal PIN, the today view only loads once you open your journal.
- on iphone and ipad, your open journal page is now covered in the app switcher once the app is in the background, and stays covered when you come back until the app reaches your journal, even if you don't use dashboard lock or a journal PIN.

### Fixed

- this is a security fix. it matters if you don't use dashboard lock, and you set a journal PIN somewhere else, such as in a browser, while the solstone app on your iphone or ipad had a journal page open in the background. that page could still be seen in the app switcher. when you came back to the app, it stayed up for a few seconds before the app asked for your PIN, or longer, such as when the app was slow to reach your journal. anyone holding your unlocked iphone or ipad could have read that page, including anything you had typed on it. your journal can't tell whether this happened. the app now covers the page once the app is in the background, and keeps it covered until the PIN screen is up.
- on iphone and ipad, if your device stops the journal page you have open, the app now usually loads it again by itself. it used to show an error and wait for you to try again.
- on iphone and ipad, if you use dashboard lock and VoiceOver, swiping forward on the locked dashboard now takes you to the unlock button. before, VoiceOver could go to a second lock message hidden behind the first, with no unlock button.

## [2.0.45 (201)] - 2026-12-24

### Added

- the solstone app on iphone, ipad and apple watch, and the solstone extension in Safari, now come in Brazilian Portuguese.

### Changed

- on iphone, ipad and apple watch, wording in Spanish, French, German and Italian is corrected and reads more naturally. a few lines in Simplified Chinese, Burmese and Telugu are corrected too.

### Fixed

- the message asking to use your microphone now says glows use it in voice mode. the message still says what you share goes into your journal, and where it stays until then. during a glow, typing on your iphone or ipad, or tapping the middle of your watch screen, turns the microphone off, as before.
- on iphone and ipad, lines that count things now read right when there is only one, such as "1 of 1 note in your journal". in languages other than English, lines about how many folders are on do too, lines about alerts now read naturally, and the note that a folder overlaps with another folder or your Obsidian vault now reads right.
- on iphone, the watch page now shows the solstone version on your watch as soon as you've opened the app there. before, it waited for a first watch recording, so it never showed if you only used glow on apple watch.
- in languages other than English, the watch page's version details, update steps and waiting-to-sync line on iphone now show in your language.
- on apple watch, in German and Hindi, "heavy day" under "my period" now clearly means heavy flow.
- on iphone and ipad, when an Obsidian vault has the same name as one you shared from another device, the "continue with this vault?" question now shows the day the other one was last shared, such as "november 8". it used to show a long timestamp.
- on iphone and ipad, the "try now", "send again to review" and "review in your journal" buttons for a file now have VoiceOver names that start with the words you see.
- on iphone and ipad, when something you do in the solstone extension in Safari doesn't work, such as pausing or adding a site, it now shows an error instead of failing silently or saying it worked.
- on iphone and ipad, when Safari pages have waited more than a week, the solstone extension now asks you to open the solstone app to check on them, instead of saying they go into your journal when you do.

## [2.0.44 (200)] - 2026-12-22

### Changed

- on iphone, the watch page now shows which solstone version is on your watch, the latest one this iphone has for it, and whether your watch is up to date.
- on iphone, the watch page has new steps for when your watch doesn't update by itself.
- on apple watch, glow now uses the scene you picked on your iphone. before, it switched between stars and garden each time.
- on apple watch, glow now opens the way you left it, in voice or in notes. when it opens in notes, the microphone stays off.
- if you use another language the app supports, the choices you tap in glow on apple watch, the notes they save, and a few pairing and connection instructions now show in your language.
- if you use another language, the watch page's new version details, update steps and waiting-to-sync line show in English for now.

### Fixed

- on apple watch, the start button sits higher again, clear of the bottom edge, where it's easier to tap.
- on apple watch, glow now moves with your voice at an ordinary speaking level. before, it hardly ever did.
- on apple watch, a short swipe up now closes a glow. on the notes screen, the swipe can start a little higher up.
- on apple watch, tapping a dimmed screen during a glow now only wakes it. before, the tap could also switch you to notes.
- on apple watch, the guide to how glow works now opens as its own page, with larger text and a close button.
- on iphone and ipad, the app now does less work while it runs, including during large uploads to your journal.
- on iphone and ipad, when your journal has stopped accepting this device, the app can now keep saying "pair again" after you close and reopen it. before, it could look as if you had never paired.
- if your iphone or ipad hasn't reached your journal for a long time, it now reconnects on its own once it can reach your journal on your home network or VPN again. before, on some setups it could forget your journal and ask you to pair again.
- on iphone and ipad, if solstone couldn't reach your journal and is waiting to try again, tapping your journal on home now tries right away. before, you could wait more than half a minute.
- on iphone and ipad, some Telugu and Simplified Chinese wording is corrected.

## [2.0.43 (199)] - 2026-12-21

### Changed

- on apple watch, home now tells you when a glow is still waiting for your iphone to take it.
- the solstone app icon is now a flat sun. on iphone and ipad it sits on plain cream, has a dark version and follows your clear and tinted icon settings. on apple watch it sits on black.
- on iphone and ipad, if you use another language, a few pairing and connection instructions show in english for now.

### Fixed

- opening a glow on apple watch no longer closes the app right away.
- removing glows your journal refused now says how many will be removed. before, it asked about one glow and removed all of them.
- if a restriction on your iphone blocks Bluetooth for solstone, the Garmin watch page now says so instead of sending you to settings.
- when your journal refuses a glow and sending it again wouldn't help, glow settings no longer offers "try again". the glow stays on your device until a journal takes it or you remove it.
- on iphone and ipad, when your journal has stopped accepting this device, home's status button now says "pair again", and status and your journal's screen say why and let you pair again, instead of saying "connecting…" or "can't reach your journal".
- in status, "confirm the mark" now sits right under the message when your journal's mark is waiting for you.
- on iphone and ipad, the green banner asking you to "re-pair" is gone. it covered home's menu and status buttons.
- at the largest text sizes, home's status button no longer cuts off how many are waiting when it says "confirm the mark".
- when your device can't reach your journal, status now suggests checking that your journal is running and not blocked by a firewall, and, if you connect directly, that it's on the same network as your device.

## [2.0.42 (198)] - 2026-12-21

### Added

- once your journal is on 2.0.117 or later, you can open a glow on apple watch by pulling down or turning the Digital Crown up in the solstone app to speak or tap notes. what you share stays on your watch until it can go to your iphone, and from there into your journal. a watch recording that's running pauses while glow is open and picks up again afterward.

### Changed

- on iphone and ipad, more of the app now follows your device's language across the nine languages the app supports beyond english, including parts of glow, home and onboarding. anything not yet translated stays in english.
- before you connect a journal, the top status button now reads "on this device" when nothing is waiting, home ends with "create your journal" and "i already have a journal" in place of buttons that floated at the bottom, and rows that need a journal say "needs a journal".
- the connect screen now uses a single back button, a single "scan a code" option, a "paste pairing link" field, and a "connect" button. on iphone and ipad, the line under "i already have one" now says "paste a pairing link or scan a code" to match it.
- choosing which computer your journal will live on now shows mac, windows, and linux icons.
- turned-off audio, screen and location sources on home now say what they take in for your journal.
- on iphone and ipad, replacing a device now says that this device takes over the selected device's name and history in your journal, and that the selected device will lose access to your journal.

### Fixed

- the welcome screen no longer cuts off buttons on iphone in landscape, and its title and subtitle are no longer cut off. the ipad mini portrait sidebar no longer covers half of the journal setup pane.
- before you connect a journal, the status sheet now shows journal setup actions higher up, on a solid background, and setup pages that wait for a journal, like calendar, photos, Safari and screenshots, now offer "create your journal" and "connect your journal" buttons.
- apple watch status stays quiet and shows "—" when the watch queue is unknown or out of date instead of "all caught up" or 0 waiting. the live activity no longer shows "0 waiting to sync", and the small home screen widget picker no longer offers apple watch as a source.
- the Garmin watch tile only shows active while the watch is connected, and its page no longer explains how audio travels when Bluetooth is off or blocked, or you haven't connected a journal.
- on iphone and ipad, status, pairing, and transfer-receipt messages now say "this device" instead of "this phone" or "your phone". background sync completion now says "reached your journal", and paired sources show "getting ready…" while starting.
- several error messages in audio and transfers now use plain wording instead of raw internal codes, watch diagnostics now hide web addresses and file paths in error details, and the replacement-device picker no longer shows full device identifiers.
- VoiceOver now reads the home status button without repeating the count, labels the landscape more options menu in settings, and says the apple watch button starts audio, cancels starting it, or stops it, instead of turning the app on or off.
- watch update instructions now start with "if it's on, tap stop on your watch."
- when the camera is restricted on your device, glow now shows a notice instead of a settings link.

## [2.0.41 (197)] - 2026-12-20

### Added

- if older audio from this device couldn't reach your journal, you can now save a copy from the audio screen to a place you choose.
- on iphone and ipad, the welcome screen now shows a short animation of your memories moving from this device into your journal, with a replay button. it stays still if Reduce Motion is on.

### Changed

- on iphone and ipad, the welcome screen now leads with "let's start remembering", which starts you on this device before you connect a journal. until you do, home shows how many memories are waiting on this device and opens a list of them by source.
- on iphone and ipad, when you confirm a journal, you see how many memories are waiting and that they will go to that journal.
- on iphone and ipad, setting up calendar, photos, Safari, screenshots and new folders now waits until you connect a journal, and the screen says so.
- on iphone and ipad, "create your journal" now asks which computer your journal will live on (mac, windows or linux) before you share or open the install page.
- on iphone and ipad, connecting a journal now opens with a place to paste a pairing link, and the camera starts only when you choose scan. "show me where" walks you through finding "pair a device" in your journal's dashboard.

### Fixed

- on iphone and ipad, when you set up a folder, the file counts and the confirm button now match how far back you picked. when nothing falls in that range, the button says "start from today" and now starts from today.
- on iphone and ipad, if you start pulling down while home is scrolled partway, the pull now continues into glow when home reaches the top, and dragging a switch or slider no longer pulls glow open. VoiceOver no longer reads home's buttons while glow is open.

## [2.0.40 (196)] - 2026-12-19

### Changed

- on iphone and ipad, the glow guide is now an animated grid that shows how glow works, and it follows light and dark.
- on iphone and ipad, pulling down on home now moves home with your finger and shows glow underneath, and swiping up on glow slides back to home. glow opened by pulling down, or with ⌘G, now starts in the mode you used last, voice or typing.

### Fixed

- on iphone, if a Garmin watch re-sent audio from the start after missing a reply, only the earlier part could be queued for your journal while the solstone app still told the watch the rest arrived. it now checks each re-sent piece first, and two different recordings are no longer mistaken for one.
- on iphone and ipad, a note you delete in Obsidian could still go into your journal. when it is missing on two checks in a row before a five-minute segment closes, the solstone app now drops all waiting changes for it. a note not yet in a closed segment stays out of your journal; for one already in a closed segment, only removal notices for the names and folders it was included under go into your journal instead.
- on iphone and ipad, opening glow in voice mode no longer flashes the dark typing screen first.
- on iphone and ipad, removing or updating a tile in your journal while it is open now closes it shortly after.
- on iphone and ipad, returning to the tiles view from an open tile now refreshes the list so a removed tile no longer stays on screen.
- on iphone and ipad, after a fresh install, pairing with your journal on the same network could show that local network access was off while the system permission prompt was still on screen. the app now waits a short while for your choice and continues pairing on its own when you tap Allow, so you don't have to try again.
- on iphone and ipad, the app could time out waiting for screen sharing if you paused briefly on the system sheet right before starting, or skip a few screen frames. it now waits a little longer for screen sharing to start, and the diagnostic snapshot now includes more screen-sharing startup and skipped-frame detail.

## [2.0.39 (195)] - 2026-12-18

### Added

- on iphone and ipad, the solstone app now appears in the share sheet for web pages and links. sharing a page from Safari brings its title, web address, and visible text (or selected text) into your journal, and sharing a link from another app brings the link and any title or accompanying text into your journal as text, without fetching the page.
- on iphone and ipad, the solstone app adds shortcuts to "stop audio", "open your journal", "open a glow" (starts with voice, with a keyboard option in custom shortcuts), and "type a glow". you can assign them to the action button on iphone, use them in the Shortcuts app, or ask Siri.
- once your journal is updated, you can pair with it on a newer connection, confirming your journal's mark before pairing finishes. existing pairings keep working without changes.

### Changed

- on iphone and ipad, the diagnostic snapshot you can copy now shows how the last attempt to connect to your journal ended and what ended it, and how many attempts worked or failed since the app last started. it also lists your last ten connections, with the route each one took and, when the app knew it, whether it was on wifi or cellular.
- longer glows go to your journal in five-minute sections.

### Fixed

- away from home, your iphone or ipad could run out of time trying to connect to your journal.
- on iphone and ipad, images shared from some apps could fail to come through or arrive unreadable when those apps pass them in a packaged format instead of as plain image files. the solstone app now unpacks them so they go into your journal as readable images.
- on iphone and ipad, tapping anywhere on a scene in glow settings switches to it, not only the name underneath.
- on iphone and ipad, the "turn on audio" shortcut could stop audio if it was already on. it is replaced by "start audio", which leaves audio on if it's already running, and if you already added the old shortcut, pick "start audio" instead.

## [2.0.38 (194)] - 2026-12-17

### Added

- on iphone and ipad, photos now has a "turn off photos" button, including while your library is still being scanned. it stops photos, clears the photos waiting to go to your journal, and tells your journal to turn photos off, while photos already in your journal stay.
- on apple watch, you can now start audio in solstone from the action button, control center, or a shortcut, and use it again to stop.

### Fixed

- on apple watch, the app does less work between tapping start and turning on the microphone.
- your apple watch could keep copies of recordings long after they reached your iphone. the watch now checks with your phone again and removes the copies your phone confirms it received.
- on iphone and ipad, the control center audio control (and the action button on iphone) stayed unavailable until you paired a journal, or fell out of sync when audio started or stopped in the app or stopped on its own.

## [2.0.37 (193)] - 2026-12-16

### Fixed

- on iphone and ipad, a glow you made could have brief gaps in the audio.

## [2.0.36 (192)] - 2026-12-15

### Fixed

- on iphone and ipad, opening a tile in your journal's tiles view could say "this device or app version can't open tiles yet." if your journal opened before home finished checking in, or on ipad when home was hidden. once your journal is connected, tiles now open without closing and reopening your journal.
- on iphone and ipad, the app now does less background work while checking for Safari pages, keeping audio on, or staying connected to your journal, and skips refreshing widgets when nothing has changed.

## [2.0.35 (191)] - 2026-12-15

### Changed

- on iphone and ipad, the app's connection to your journal now runs on new code. you stay paired after updating. the new code also changes how the app handles replies that carry no content.
- the licenses page under "about solstone" now lists the libraries that connection code uses.
- when you have notifications on, the notifications the app shows for your journal now play your device's default sound.

### Fixed

- on iphone and ipad, tapping a notification that has no page to open while your journal isn't reachable now says "your journal isn't reachable right now."
- on iphone and ipad, backing out of a notification's "couldn't open" screen no longer brings it back the next time you open solstone.

## [2.0.34 (190)] - 2026-12-14

### Changed

- on iphone and ipad, the status screen now offers "keep syncing in the background" when a large batch or large file is waiting to go to your journal, and picking or dropping a large import starts background syncing right away when the system allows.
- on iphone and ipad, background sync progress now shows how much of a transfer is done instead of counting whole items, and background syncing waits through brief connection drops so transfers can continue once your journal reconnects.

### Fixed

- on iphone and ipad, syncing an import in the background and saving a journal copy no longer show file names on the lock screen or Dynamic Island.
- on iphone and ipad, the status indicator on home and the status screen now agree on what's syncing and what's waiting. the waiting count covers only finished items waiting to go to your journal. status shows "syncing" only while items are moving and "waiting" when they are between transfers. a recording or screen share that also carries location is listed once, under audio or screen.
- on iphone and ipad, finishing a background sync while the solstone app was open could close the connection to your journal.
- on iphone and ipad, checking calendars, folders, screenshots, and Obsidian in the background did not connect to your journal when photos was off. background sync now connects and catches up on waiting items across your enabled sources when the system gives the app background time.
- photos no longer says "needs attention" during brief offline moments or when your journal is busy. if the first scan can't finish right away, home stays on "setting up" while it retries and the photos page explains what happened.
- Garmin watch now lets you tap "try again" to reconnect a stalled Bluetooth link instead of closing the app. it shows "Bluetooth is off" instead of "needs attention" when Bluetooth is off, stays in setup until you've paired a watch, and links to the Connect IQ Store if the watch app needs an update.
- Obsidian now offers "try again" if saved vault changes can't be read or a change can't be saved. the vault picker stays hidden while saved changes can't be read.
- Safari no longer flashes "checking…" or "needs attention" before you set it up. you can tap "try again" when storage for Safari pages is full or Safari pages on this device can't be read, and you can retry or remove pages that couldn't go into your journal.
- imports waiting on a journal re-pair no longer say "needs attention" on home, and the import page offers a button to pair again.
- location now offers both opening settings and matching your detail level to what's allowed when permission is below what you picked, and shows a message with a "try again" button if location can't start.
- audio tells you to free up space and shows a retry button when this device is full.
- apple watch returns to setup if you remove the watch app, lets you clear an update notice if you already removed it, and lets you dismiss a notice that watch audio stopped on its own.
- folders now wait for two read failures in a row before saying "needs attention".
- screen sharing lets you dismiss a past notice, and glow settings lets you retry or remove a glow that couldn't reach your journal.

## [2.0.33 (189)] - 2026-12-13

### Fixed

- recent imports now show when a file reaches your journal. the app waits for your journal to confirm whether the import finished or failed. expired reviews now say "expired".
- the screenshots row in import no longer says screenshots come in on their own before you set them up.
- on iphone, a waiting transfer no longer makes apple watch say "needs attention". if the watch does need attention, tap it to see the issue.
- Garmin watch no longer says "needs attention" just because you haven't paired your device with a journal yet.
- Obsidian no longer flashes "checking…" during routine checks or says "needs attention" for an incomplete check or a delivery issue. if the app loses access to your vault, you can choose it again from the Obsidian page.
- if you choose a folder again and the app can't open it, you'll now see a message on that folder's page.
- the pause button for location now appears only after you turn location on.

## [2.0.32 (188)] - 2026-12-13

### Added

- with your journal on 2.0.109 or later, pull down on home to open a glow. speak a thought or tap the middle to type. your front camera is on by default, and pictures go into your journal. swipe up to finish.

### Fixed

- if you switched apps during the countdown, the solstone app could lose track of screen sharing. it now waits for the first frame before showing that you're sharing your screen.

## [2.0.31 (187)] - 2026-12-13

### Added

- on iphone and ipad, you can now read the licenses for the app's Rust libraries under "about solstone", on the "licenses" row.

### Fixed

- an import could look finished too soon. the copy now stays on your device until your journal confirms it received the item.
- if the app lost access to a calendar while checking for changes, events could appear as removed in your journal.
- the folder settings now explain which files the app skips and when only a file's name and details go into your journal.
- the instructions for starting and stopping screen sharing could appear in english even when the rest of the app was in your language.

## [2.0.30 (186)] - 2026-12-12

### Added

- on iphone and ipad, the diagnostics you copy or share now include what screen sharing was last doing: when the solstone app's screen sharing last checked in and how much memory it was using.

### Changed

- on apple watch, after you tap start, the button now says "starting…" until the microphone is on, and your watch taps your wrist once when it is. tapping "starting…" cancels.
- on iphone and ipad, the note before you start or stop screen sharing now says to tap the start or stop button in the sheet that comes up.

### Fixed

- when you turn off transcripts for a folder, the solstone app now leaves more chat and transcript exports out of your journal. for example, if it recognizes a transcript header in a spreadsheet but can't read the rows, it skips the contents even when documents are on.
- on iphone and ipad, when this device runs out of space while you share your screen, screen stops and says the device is low on storage. before, it showed a general error.
- on iphone and ipad, screen no longer stays on "setting up" after you start sharing. if sharing started and then stopped before the solstone app caught up, screen says sharing ended. a share that ios starts later is still picked up.
- on apple watch, if you leave the solstone app before the microphone is on, it no longer says "microphone unavailable" when you come back. it tells you that you left too soon, so you know to tap start and wait for the wrist tap.

## [2.0.29 (185)] - 2026-12-11

### Added

- on iphone and ipad, when audio, location, screen, Obsidian or a folder needs attention, the diagnostics you copy or share now say why. that includes why screen video could not be saved.

### Changed

- on iphone and ipad, the status page's note about syncing in the background no longer ties it to location: it's one plain line either way.

### Fixed

- on iphone and ipad, with your journal on 2.0.107 or later, when a lot has changed in your photo library since the solstone app last checked, it now catches up in steps instead of checking your whole library again. a photo you delete and then restore before the next check is no longer left out.
- on iphone and ipad, the photos source no longer says it needs attention when a check fails only because the connection to your journal dropped, the check was interrupted, or your journal was busy. the solstone app tries again on its own.
- on iphone and ipad, the screen page no longer shows the same reason twice when screen needs attention.
- on iphone and ipad, leaving the solstone app while location is on "places + comings and goings" now closes the connection to your journal cleanly instead of repeatedly reconnecting in the background while ios suspends the app. background photo checks also verify an existing connection first and reconnect right away if it has dropped.

## [2.0.28 (184)] - 2026-12-10

### Fixed

- on iphone and ipad, the "photos in this folder" settings and status for a folder you add to the solstone app now show in your device's language across the nine languages the app supports beyond English, instead of staying in English.

## [2.0.27 (183)] - 2026-12-09

### Added

- on iphone and ipad, with your journal on 2.0.105 or later, a folder you add to the solstone app can now let your journal choose which of its photos come in. the app scans photo details first, and no photos come in until you choose in your journal how far back to go. chosen photos come in as small copies by default, and you can choose to keep original files for photos chosen from then on.

### Fixed

- opening a link from your browser to return to the solstone app on iphone or ipad now opens your journal even when the link ends with a slash, and keeps your current page when your journal is already open instead of sending you back to the start.
- on iphone and ipad, switching away from the solstone app and coming back no longer blanks your already-open journal behind a connecting screen while your connection wakes back up, and if the page needs to reload after a brief drop it comes back to the page you were on.

## [2.0.26 (182)] - 2026-12-08

### Added

- the solstone app on iphone, ipad, and apple watch (including its Safari extension and notifications) now follows your device's language across nine additional languages: Latin American Spanish, German, Italian, French, Thai, Hindi, Telugu, Burmese, and Simplified Chinese. for Burmese, the extension's description in Safari stays in English while its popup and settings show Burmese. anything not yet translated stays in English.

### Fixed

- on iphone and ipad, with your journal on 2.0.104 or later, the photos source now works on ios 26 and ipados 26 and stays ready to add copies to your journal without showing an error when your journal is already picking photos from another paired ios 27 or ipados 27 device.
- on iphone and ipad, longer status notes on source tiles now wrap up to three lines at standard text sizes (and in full at larger accessibility text sizes) instead of cutting off after two. status notes on source pages also wrap in full without clipping.

## [2.0.25 (181)] - 2026-12-07

### Fixed

- on iphone and ipad, the photos source no longer quietly stops checking for new photos when ios hits an error reading your library, after a large number of photo changes, or when a check is interrupted. the solstone app now logs what failed in diagnostics and tries again on the next check without re-adding photos already in your journal. the photos page also stops saying "up to date" when a check fails, with a "check now" button if the problem keeps happening.

## [2.0.24 (180)] - 2026-12-05

### Changed

- on iphone and ipad, home now focuses on audio, screen, import, add more, and the background sources you've turned on, retiring the "give this a tile on home" toggle. once several are running quietly, they tuck into a collapsible "running quietly" row below your tiles, while anything paused or needing attention stays on home where you can see it. when a single import is waiting for review on its own, tapping import on home opens it straight in your journal.
- on iphone and ipad, add more is now one searchable list of sources on this device, with a direct file picker under "import from another app". once your journal is updated too, it also lists syncs you can connect to your journal, one-time app importers, and what's available on other devices; tapping a sync or importer opens it straight in your journal.
- on iphone and ipad, once your journal is updated too, the photos your journal picks now wait on this device until your journal can take them. they keep going in for a little while after you leave the app, and again when ios gives the solstone app time in the background.

### Fixed

- on iphone and ipad, finishing a sync in the background no longer says everything is in your journal while photos, screenshots or Obsidian notes are still on their way. it keeps going until they're in, or until ios stops it.

## [2.0.23 (179)] - 2026-12-04

### Fixed

- on iphone and ipad, when your journal has a PIN, the solstone app now hides your dashboard in the app switcher once it's in the background.
- on iphone and ipad, when your journal has a PIN, the dashboard can no longer get stuck behind a spinner after you remove your device passcode while dashboard lock is on.
- on iphone and ipad, the note in dashboard lock settings now says your journal PIN still locks the dashboard, if you set one.

## [2.0.22 (178)] - 2026-12-03

### Added

- on iphone and ipad, you can lock the dashboard in the solstone app with Face ID, Touch ID, or your device passcode.
- on iphone and ipad, once your journal is updated too, you can import an Apple Journal export folder or .zip through the solstone app or share sheet. the app converts HEIC photos to JPEG while keeping their date and orientation, so your entries, photos and voice recordings go into your journal together.
- on iphone and ipad, when you open an invite to a shared space before your journal can take it, the solstone app keeps the invite saved on your device and tells you what your journal needs, so you won't need it re-sent. once your journal is ready, open it from the app and your journal opens the invite.

### Changed

- on iphone and ipad, in folders you've added, HEIC, HEIF, TIFF, GIF and BMP photos now convert to JPEG (keeping their date and orientation) before going into your journal.
- on iphone and ipad, when you share a note or Markdown export from Apple Notes, the app now converts HEIC, HEIF and single-page TIFF attachments to JPEG so photos show inline in your journal.

### Fixed

- on iphone and ipad, importing or sharing high-resolution 24 MP and 48 MP HEIC photos no longer fails as too large.

## [2.0.21 (177)] - 2026-12-02

### Changed

- on iphone and ipad, you can share a Markdown export from Notes with its drawings. when your journal is updated, the note and its drawings arrive together.
- once your journal is updated too, your iphone or ipad can send more photos while your journal works through earlier copies.

### Fixed

- on iphone and ipad, the share sheet now shows solstone when you share a PDF from Safari or another file or note alongside a web link, and the solstone app takes in the PDF, file or note for your journal. before, the app didn't appear in the share sheet or turned the share away as unsupported.

## [2.0.20 (176)] - 2026-12-01

### Fixed

- on iphone and ipad, when local network access is off for the solstone app, pairing now says so and where to switch it on. before, it said it couldn't reach your journal.
- on iphone and ipad, when a pairing link lists several addresses and your journal doesn't answer on any of them, pairing now gives up much sooner, instead of waiting on each address in turn.

## [2.0.19 (175)] - 2026-11-30

### Added

- on iphone and ipad, a folder in iCloud Drive can now bring in files that are only in iCloud: turn on "download from iCloud" on the folder's page. only files whose contents can come in are downloaded, and once each one is in your journal, its downloaded copy is removed from this device. the file stays in iCloud.

### Changed

- on iphone duo, open and upright, you get the full-width layout with three columns of source tiles. open and turned sideways, your sources sit beside the page you're on, with the fold between them.
- on ipad, a window too narrow to show your sources beside a page now shows the full-width layout, instead of squeezing the page into a narrow column.

### Fixed

- on iphone and ipad, the photos tile's count now goes up as your journal checks each photo. the app keeps going through a large selection while it's open. if the connection drops, the app picks up where it left off.
- on iphone duo and ipad, opening your journal, settings, status, or add more in the full-width layout and then turning the open iphone duo sideways, unfolding it sideways, or widening the window now carries that page into the side-by-side layout instead of leaving a sheet or drawer over it. if your journal was open, it keeps your place.
- on iphone duo and ipad, the greeting no longer gets cut off in the side-by-side layout or shrinks when turning upright, the bottom journal bar stays centered instead of stretching across the full screen, and the journal setup cards stack cleanly when the page beside your sources is narrow.
- on iphone duo's cover display, opening settings now hides the menu button instead of leaving it over your tiles.
- on iphone and in narrow ipad windows, the add more sheet now has a done button.
- on iphone and ipad, a folder in iCloud Drive now counts the files that are only in iCloud, including those in subfolders this device hasn't opened, instead of leaving them out.
- on iphone and ipad, a document saved as a package, one item in Files that's really a folder of parts, is now left out, instead of being read as separate files.
- on iphone and ipad, pairing now works when your device reaches your journal through a VPN.
- on iphone and ipad, when your journal's pairing window has closed, the app now asks you to show a new pairing code on your journal. before, it said it couldn't reach your journal.

## [2.0.18 (174)] - 2026-11-29

### Fixed

- on iphone and ipad, when your journal is too old for folders, choosing a facet for a folder now asks you to update your journal first, instead of saying your journal is offline.
- on iphone and ipad, when your journal stops choosing photos because it couldn't confirm which photos you took, the photos page now says so and what to do. before, it kept showing the scan as still running.

## [2.0.17 (173)] - 2026-11-28

### Added

- on iphone and ipad, you can now add folders from Files as a source, once your journal is up to date. choose which file kinds come in, pick an optional facet, and preview the item count and estimated work before anything goes into your journal. when you set up a folder, you can bring in its older files or start from today. changes come in while the app is open, and ios or ipados may also allow checks in the background, or you can tap "check now" on a folder. files stored only in iCloud aren't downloaded by the solstone app; they come in once they're on your device. you can pause, resume, turn off, or remove each folder anytime without changing what is already in your journal or on your device.

### Fixed

- on iphone and ipad, when your Photos library reports many changes during a sync, such as while photos download from iCloud, the solstone app now works through them one pass at a time instead of running overlapping passes.

## [2.0.16 (172)] - 2026-11-27

### Added

- on iphone and ipad, once your journal is up to date, a copy you export from it now saves straight to the folder you pick in Files, and the solstone app checks the saved file. saving keeps going in the background while the system allows, and you can resume where it left off after a pause or connection drop.

### Fixed

- on iphone and ipad, when the connection drops partway through a large import, the rest of the file now goes into your journal in smaller pieces from where your journal left off, then in larger ones again once your journal is receiving them quickly.

## [2.0.15 (171)] - 2026-11-26

### Added

- on iphone and ipad, you can now connect your Photos library as a source, once your journal is up to date. after you allow full Photos access, the app first scans only photo details, so you can choose a date range in your journal before any photos come in. the solstone app then takes in small copies of the photos your journal picks and adds them to your journal. hidden photos are never read, and nothing in your library is changed. you can pause or resume anytime from home or the photos screen.
- on iphone and ipad, large files you import now go into your journal in pieces. they pick up where they left off after a network change, switching apps, or a lost connection, without sending finished pieces again. the import tile and import screen show progress as your journal receives the file and show when a transfer pauses to reconnect. from the import screen, you can keep a large import sending in the background or cancel it. smaller files, and imports to an older journal, still go in as before.

### Fixed

- on iphone and ipad, while audio is on, the connection to your journal now stays open after you lock the screen or leave the app, so audio keeps reaching your journal and your journal keeps showing this device as connected. when audio stops in the background while connected, the last stretch of audio reaches your journal before the connection closes. before, locking the screen closed the connection until you opened the app again.
- on iphone and ipad, if you delete a screenshot from Photos while it is waiting to sync, the solstone app now drops it and removes its waiting copy on this device. before, a waiting screenshot could still go into your journal later.

## [2.0.14 (170)] - 2026-11-25

### Fixed

- on iphone and ipad, when you tap "enable background for this sync" for waiting items, ios now lets it keep going after you switch away, and the connection to your journal stays open while it does. before, the sync stopped shortly after you switched away.
- on iphone and ipad, a waiting import file now goes into your journal straight from the copy already on your device, with no second copy written first. before, each upload attempt needed extra free space equal to the file's size.
- on iphone and ipad, if your journal stops accepting this device while imports are waiting, the import queue now pauses and stays waiting until you pair again. before, waiting imports showed as needing attention one by one.
- on iphone and ipad, files over the app's import size limit are now refused before the app tries to add them to your journal. before, a large file could be saved on your device and refused later by your journal.

## [2.0.14 (169)] - 2026-11-24

### Fixed

- on ipad, when you switch to another app and come back, or when the connection to your journal drops for a moment and comes back, the journal page stays as you left it. before, switching away or reconnecting could reload the page and lose what you were in the middle of.
- on apple watch, when a recording fails right as it starts, the app now discards the empty audio file so it doesn't go into your journal, while any location from that stretch still does. screen sharing on iphone and ipad no longer saves empty audio files either.

## [2.0.14 (168)] - 2026-11-23

### Changed

- on iphone and ipad, the import screen now shows each file waiting on this device and where it stands, and you can remove one from there. under that, your latest files to reach your journal in the last day are listed, and a tap opens one in your journal.
- when your journal saves an import that needs you to look it over before it starts, like an Apple Health export, the solstone app now says it's ready to review, and its "review in your journal" button opens it there. before, it showed as needing attention.
- the import tile on home now shows when files are waiting, ready to review or need you.

### Fixed

- on iphone, when the connection to your journal drops for a moment and comes back, the journal page stays as you left it. before, it loaded again and lost what you were in the middle of.
- the permission prompts your iphone or ipad shows now name the app solstone. before, some of them said "solstone-swift".

## [2.0.14 (167)] - 2026-11-22

### Changed

- on iphone and ipad, where the law requires it, the solstone app now asks the App Store for your age range when it starts. your age range is never saved or sent anywhere. if the answer is under 13, the app stops. if you're 13 to 17 and a parent must approve an update, the app waits for their approval. this happens when you update from a version before this one, or when the app's age rating changes. in the same cases, Apple may show adults a one-time notice.

### Fixed

- on ipad, with an up-to-date journal, a file you drag onto its import page now goes into your journal. before, the drop did nothing.

## [2.0.14 (166)] - 2026-11-21

### Added

- when another device brings Obsidian notes or calendar events into your journal, your iphone or ipad shows which device they come from.
- on iphone and ipad, with an up-to-date journal, files you choose on its import page keep going into your journal after you leave the page.
- the import screen has a "more imports" button that opens your journal's import page.

### Changed

- the solstone app now takes any file you share or choose, and your journal works out what it is. before, it turned away files like a ChatGPT export.
- a long upload, like a large Apple Health export, now keeps going for as long as it is still moving. before, it stopped after 30 minutes.

### Fixed

- on iphone and ipad, the solstone app now responds sooner when you open it or come back to it. before, it could stop responding for a few seconds.

## [2.0.14 (165)] - 2026-11-20

### Fixed

- photos you share from your iphone or ipad, HEIC photos included, now land in your journal on the day they were taken, when they carry that date.

## [2.0.14 (164)] - 2026-11-19

### Fixed

- the solstone app now says connected only once your journal has answered. before, an iphone or ipad your journal no longer accepts could briefly show connected.
- on iphone and ipad, when the connection to your journal comes back, the solstone app now reopens the page you were on. before, it went back to the start of your journal.
- on iphone and ipad, the status screen now says "nothing yet" once for a source that hasn't taken anything in. before, it said it twice, under both headings.

## [2.0.13 (163)] - 2026-11-17

### Changed

- on ipad, when the left column is showing, your journal now reaches the top of the screen. the bar above it only repeated your journal's two words, which already show at the bottom of that column.

## [2.0.13 (162)] - 2026-11-16

### Fixed

- on iphone and ipad, a journal link you open from ChatGPT or Microsoft Edge now takes you to that place in your journal. before, the app opened but stayed where it was.

## [2.0.13 (161)] - 2026-11-15

### Fixed

- on iphone and ipad, when your journal asks you to confirm something, like unpairing a device or redoing a day from scratch, the solstone app now shows you the question. before, it answered every one as if you'd pressed cancel, so nothing happened.

## [2.0.12 (160)] - 2026-11-14

### Fixed

- on iphone, a journal link opened before you connect now opens in your journal after you confirm its mark.
- on iphone and ipad, the app uses less battery while it isn't on screen, and writes to storage less often as your Obsidian notes, screenshots, location and watch recordings come in on their way to your journal. the apple watch app also does less work each time a recording reaches your phone.

## [2.0.12 (159)] - 2026-11-14

### Fixed

- on iphone and ipad, when a call or another app has the microphone, audio now reads "paused" the whole time. before, it could stop partway through and read "needs attention" until you tapped retry.
- on iphone, diagnostics now lists "needs attention" for your apple watch once when the watch falls behind. before, the same line could repeat every few seconds for up to half a minute.

## [2.0.12 (158)] - 2026-11-13

### Added

- on iphone and ipad, journal links open in the solstone app. opening the same link again reloads it, and try again keeps the link if your journal couldn't be reached.

### Fixed

- on iphone and ipad, the app no longer writes to storage every few seconds when nothing has changed, which could bring up an "app wrote too much to storage" problem report.

## [2.0.11 (157)] - 2026-11-12

### Changed

- on iphone and ipad, the "before ios asks" note for screen now shows just once. after that, the screen switch and the "start screen" button open the system's screen sharing sheet straight away.

### Fixed

- on ipad, the "before ios asks" note for screen is now tall enough to show its button.
- on iphone and ipad, when you pair a new journal, or your journal again after unpairing, your Obsidian notes go into it and calendar and screenshots ask again how far back to start, as when you first turned each one on. before, only notes you changed afterwards reached it, and calendar brought in nothing from before you paired.

## [2.0.11 (156)] - 2026-11-11

### Added

- on iphone and ipad, Obsidian is now a source. choose your vault inside the Obsidian folder in On My iPhone (On My iPad on ipad) and turn it on, and its notes go into your journal, then each one as it changes. the app checks your vault while it's open, and ios may also allow a check in the background. your vault stays as it is. vaults in iCloud or another file provider aren't supported yet.
- on iphone and ipad, screenshots is now a source. turn it on and choose how far back to start; you'll see how many screenshots there are before any come in. after that, the screenshots you take go into your journal. the app looks for new ones while it's open, and ios may also allow a check in the background, so a screenshot can take a while to arrive. a screenshot saved as HEIC goes in as a PNG. the screenshots source needs full access to your photos.

### Changed

- import no longer brings in photos from your library or the photo picker. screenshots come in through their own source, and you can still send any photo to the solstone app from Photos with the share button.

### Fixed

- the "so far" and "last taken in" rows on the status screen, and each source's page, now update while you're looking at them, instead of only when you come back to them.

## [2.0.11 (155)] - 2026-11-09

### Added

- with All Websites (or Other Websites) set to Allow in Settings, the solstone extension's settings in Safari now have a field to leave a site out by typing its address, so it stays out before you ever open it. they also say that Safari's own settings don't show the sites you leave out.
- on iphone and ipad, the status screen and each source's page show how much each source has taken in for your journal on this device since this update, and when it last took something in.

### Fixed

- the app's status and the widgets now count pages from Safari and imports still waiting on this device.
- opening location for the first time shows its setup choices.
- the medium widget's description names the sources it shows.
- buttons across the app are easier to read: dark text on the orange ones.

## [2.0.11 (154)] - 2026-11-08

### Changed

- with All Websites (or Other Websites) set to Allow in Settings, the solstone extension takes in every site you don't leave out, and all of it goes into your journal. if you used the solstone extension before this update, only the sites you'd added go in until you choose otherwise.
- turning on location at a fuller setting goes straight to ios's own prompt.
- the Safari page asks which sites you want in your journal: every site, or sites one at a time.
- the solstone extension no longer offers a small icon on the pages that go into your journal.

### Fixed

- if "open Settings" on the Safari page doesn't land on the solstone extension, the page now tells you where to find it when you come back.
- on ipad, the Safari page points to the extensions button in Safari's address bar, where ipad keeps the solstone extension.
- on iphone, the Safari page keeps the site you're typing above the keyboard. the keyboard's go button now opens the site in Safari.
- the Safari page's buttons are easier to read: dark text on the orange buttons.
- on iphone, the Safari page says the solstone extension is further down Safari's page menu.
- on ipad, the solstone extension's window in Safari is now wide enough to read.
- if you say no when Safari asks to allow a site, the solstone extension no longer shows your answer in red, as if something went wrong.

## [2.0.11 (153)] - 2026-11-06

### Changed

- before you connect a journal, the app shows one setup screen wherever you start from: set up a journal, or connect the one you already have.
- before you pair, the status at the top of home now reads "not paired".

### Fixed

- before you pair, the "your · journal" mark is now easy to see on any background, including the evening home screen on ipad.
- photos you bring in from your library or the photo picker now reach your journal under their own names, instead of all being called image.jpg or image.png.

## [2.0.11 (152)] - 2026-11-05

### Added

- the solstone extension for Safari now comes with the app on iphone and ipad. on the app's Safari page, turn it on and add your first site. it keeps taking in pages from the sites you add, even while the app is closed, and what it takes in waits on your device and goes into your journal the next time you open the app.

### Fixed

- coming back to the app with your journal open no longer flashes "can't reach your journal" and a try again button while it reconnects. you see it connecting, then your journal.

## [2.0.11 (145)] - 2026-11-04

### Added

- when something other than your journal answers, the status screen now tells you and shows both marks to compare.
- about solstone now has a licenses row that shows the third-party notices for what the app is built with.

### Changed

- opening your journal in the app no longer starts from scratch after the connection drops, when you come back to the app or when you reopen it. forgetting your journal also clears what the journal page left on this device.

### Fixed

- answering "that doesn't match" or backing out when you pair again now keeps your current pairing.
- the status at the top of home now says connected only once this device has reached your journal in the last few seconds. it changes within seconds when the connection drops and as soon as this device reaches your journal again. it also flickers less when you open the app or while things sync.

## [2.0.11 (144)] - 2026-11-03

### Fixed

- this is a security fix, please update. someone who got you to use a pairing link or code they made could pair this device with their journal while it showed your journal's mark. what you share with the solstone app on this device then goes to their journal. this device now works out the mark itself, so a link or code someone else made shows their journal's mark, not yours. if you paired before this update, compare the mark this device shows with the one in your journal's network app, opened on the computer your journal lives on, not from the solstone app. if they don't match, forget this journal and pair again with a code from your journal.
- when your journal's mark can't be worked out, it shows as unavailable.
- if your answer to the mark question can't be saved, the screen says so and you can try again.

## [2.0.10 (143)] - 2026-10-30

### Fixed

- on apple watch, a few seconds after you lowered your wrist, the sun could disappear and leave only the time on a black screen. the sun now stays with your wrist down.

## [2.0.10 (142)] - 2026-10-29

### Changed

- on apple watch, the sun is now always the background, not only with your wrist down. the first screen shows just the sun, the start or stop button, and a short note when something needs attention. turn the Digital Crown to see how long audio has been running, and the rest of the details. when a note shows, you can also tap it to go straight to the details.
- on apple watch, the night sky now shows with your wrist up too: stars, the aurora and the meteor shower. the aurora now also shows with your wrist down.

## [2.0.10 (140)] - 2026-10-28

### Fixed

- when a call or another app takes the microphone while audio is on, audio now shows paused and says "another app took the microphone." instead of staying on and then showing a problem. if audio hasn't come back on its own once the call is over, tap resume.
- when audio, location or screen needs attention, its tile now says what's wrong, like "location access is off." instead of "something's not getting through." with VoiceOver, the tile reads that line too.
- when storage is full or microphone access is off, the button on the audio page now says start instead of retry.
- when location needed attention because its detail level asked for more than ios allows, picking a detail level ios allows on the location page now starts location again. before, it stayed stopped.

## [2.0.10 (139)] - 2026-10-27

### Fixed

- after a problem with audio, the status said "audio was interrupted" and kept saying it. now, when something you shared doesn't reach your journal, the status says there's a gap and which day, and it clears once you've opened it. something you remove from your iphone or ipad yourself never shows as a gap.
- when audio on your watch stops itself, the watch tile on your iphone now says so for a day, instead of until you start again.
- when you share your screen while audio is on, and audio on your iphone or ipad ends up with nothing for that stretch, the sound from your screen video now reaches your journal instead.

## [2.0.10 (138)] - 2026-10-25

### Added

- the night background now has gold stars and, around the middle of the night, a brief meteor shower and an aurora on iphone and ipad, with stars and still meteor trails on apple watch.

### Changed

- when you set up calendar, every calendar starts off, and so does one that shows up on your phone later. you switch on the ones you want before anything comes in. the calendar page now says that what's already in your journal stays when you pause or switch a calendar off.
- the audio page no longer asks you to pick meeting or voice memo. audio no longer stops on its own when it gets quiet.
- the watch tile, the watch page and the solstone app on your watch no longer count what is "confirming with your iphone": it was already on your iphone.

### Fixed

- when the solstone app on your watch has an update waiting, the watch tile now asks you to update it and the watch page shows how. before, it could look fine while your watch waited.

## [2.0.10 (135)] - 2026-10-22

### Added

- import can now bring in photos from your library: choose an album and a range of dates, see how many photos that is, then import them. you can pause or stop partway, and the photo library screen shows whether your journal has described the newest ones yet.

- you can now bring your calendar into your journal. you choose how far back to start.

### Changed

- photos you pick from the photo picker now show "from Photos" too when you open one from "on this device".

### Fixed

- when your journal says your iphone or ipad is no longer paired with it, the app now asks you to pair again right away, instead of saying it can't reach your journal.

- if your journal keeps refusing your iphone or ipad, the app now stops trying to reach it until you pair again.

## [2.0.9 (133)] - 2026-10-20

### Added

- if you open solstone before setting up a journal, you can now open the setup page at its steps for starting a journal, send yourself a link to those steps, or connect a journal you already have. what you share waits on your iphone or ipad meanwhile.

### Changed

- a pairing link you open on your iphone or ipad now fills in the pairing screen and waits until you tap "pair this device", instead of connecting right away.

## [2.0.9 (131)] - 2026-10-17

### Added

- import now lets you choose photos and files from inside the app, without going to the share sheet. you can also drag them onto the import screen. choosing photos this way doesn't give the app access to your photo library.

### Changed

- on the "on this device" screen, what you send from the share sheet or choose or drop on the import screen is now labelled "import" instead of "share sheet". the import screen now lists text among what you can import.

- the event log on the status screen now tells you when your journal turned a request away because it was busy, separately from a lost connection. the latest of each kind stays visible for seven days, including after reconnecting or reopening the app, and is filled in when you choose "report a problem" in help.

### Fixed

- the status screen no longer shows a number beside each source under "what is waiting". one item can hold audio, location and screen together, so those numbers could add up to more than the waiting count above them. that count is the one to go by.

## [2.0.8 (128)] - 2026-10-12

### Changed

- the event log you can export from the status screen now gives your journal's reason for anything it turned away and, for the audio it turned away most recently, the date and time it was named with. when you send it to ask for help, it shows what happened.

- when your journal turns audio away because of how it was labelled, the app no longer tries it again every time your iphone or ipad reconnects. that audio stays on your iphone or ipad, and the app tries it again about once a day, after the app or your journal updates, or when you tap "try now" on it.

- when everything waiting on your iphone or ipad is audio your journal turned away for how it was labelled, the app no longer keeps working in the background for it after you leave the app, and doesn't show "still syncing to your journal" for it. that audio still shows as waiting.

- your apple watch now passes its audio to your iphone one recording at a time, oldest first, and on your iphone or ipad each source's audio goes to your journal oldest first. new audio no longer jumps ahead of older audio from the same source, unless that older audio keeps failing to go through.

- on a location item's page, the hint above "open journal" now says the places were added to your journal automatically. on any item's page, the "not in your journal yet" hint now ends "it's waiting to go in."

### Fixed

- when your journal replies that you removed the segment a recording belongs to, that means your journal already had the recording, so the app now removes its copy from your iphone or ipad, including audio from your apple watch. before, the app kept the recording as needing attention, offered to try it again, and it could go to a journal you paired with later. recordings older versions kept this way are removed when you update.

- when an item is already in your journal but your journal can't be opened from this device right now, the hint above "open journal" now says the item was added, instead of asking you to connect a journal.

- opening audio from "what is waiting" on the status screen no longer closes the app. before, on an iphone, it did this every time.

- when "try now" on an item can't try it again, the item's page now says so. before, nothing happened.

- an item's page no longer shows the raw reply your journal sent to an older version of the app. it says "your journal couldn't accept it" instead.

- on an iphone or ipad set to a region that normally uses a 24-hour clock, with 24-hour time turned off, older versions of the app named audio with a 12-hour time your journal can't accept, so it never went in. the app now renames audio whose time it can confirm to the same date and time written the 24-hour way, so it can go into your journal.

- older versions of the app could also name audio in an earlier form your journal can't accept, so it never went in. when the audio still on your iphone or ipad matches the length the app saved for it, the app now renames it to the same date and time in the form your journal accepts, so it can go in. audio it can't confirm stays on your iphone or ipad.

- if the app closes while audio is on, it can now recover the playable part of a recording with its actual duration, which can then go into your journal. audio that was interrupted stays marked as interrupted.

- the app now saves your journal's current addresses each time it connects, so once it has connected after your journal's address changes, it keeps using the new one without pairing again. before, it kept using the addresses from when you paired. this needs your journal to be up to date too.

## [2.0.7 (123)] - 2026-10-08

### Added

- when you set up a new iphone or ipad from an icloud backup or an encrypted backup on your computer taken after this version had connected your old one to your journal, the solstone app keeps its pairing with your journal and asks whether it's the same device or a new one. "same device" carries on with the old device's name and history and ends the old device's access to your journal. "new device" keeps both.
- after you pair your iphone or ipad and confirm your journal's mark, the app checks which devices your journal has paired. if it lists another device, the app asks whether this one replaces it. you can choose the device it replaces, or keep both.

### Changed

- when a source is off and a journal is paired, its page now reads "intake is off. turn it on any time." when you've paused it, it reads "you paused this. resume to start intake again." before, both lines talked about sending to your journal.
- settings no longer shows a label row, and the app names your journal by its mark once you've confirmed it. the status now says "your journal" and "through the relay" instead of "home" and "remote journal".
- forgetting a journal, unpairing this device, pairing a new journal, or stopping a pairing when it asks you to confirm the mark no longer warns you that your journal didn't confirm the unpair. your iphone or ipad tells your journal if it can reach it right then, and forgets the journal either way.

### Fixed

- when you pair your iphone or ipad with a journal again, everything still waiting goes to that journal once you confirm its mark. before, something you'd shared that was partway into your previous journal could show as "in your journal" and be removed from your iphone or ipad without reaching your new journal, and recordings your previous journal had turned away could wait for you to tap "try now".
- if some audio from your iphone or ipad can't be read, for example because the app was shut down while audio was on, including audio from before this update, the app's status and the widgets now say "audio was interrupted" where they would have said everything was caught up, and the status screen adds "some audio hasn't reached your journal."
- once your iphone or ipad is paired, tapping your journal in the app always opens it, showing the connection until it's connected. before, if it wasn't connected, the same tap could open "where your journal lives" instead.
- in the list of problem reports, the summary ios gives the app once a day about how it ran is now called "daily app summary". before, it could be called "app issue report" even when nothing had gone wrong. the problem reports screen now mentions these summaries too.
- on a slow network, like a café's wifi, connecting to your journal through the relay now gets more time before the app gives up.
- when an address refuses the connection or doesn't answer, the status screen now says "couldn't connect" or "no answer" for it. before, it could say "answered, but couldn't prove it's your journal", which made it sound like something was wrong with your journal.

## [2.0.6 (119)] - 2026-10-03

### Added

- the solstone app on your apple watch now shows its own version and build number alongside your journal's version.
- the about solstone page now shows one block with the versions of the solstone app on your iphone or ipad, on your apple watch once it has checked in, and of your journal, with a copy button so you can paste it when you ask for help. the report a problem link carries the same block.

### Changed

- the notifications page in settings now says what a notification from your journal is.

### Fixed

- this is a security fix: when you pair your phone or ipad with a journal, nothing you've kept on it goes to that journal until you confirm it's your journal. before, what you'd kept could start going to it as soon as pairing finished, even to a journal you then said wasn't yours. if you paired before this update, you won't be asked.
- the widgets now say when a pairing is waiting for you to confirm your journal's mark, instead of showing that everything is caught up.
- while a pairing waits for you to confirm your journal's mark, the app's status and the status screen say so, and the status screen can ask you again. before, the status could read as connected or syncing while nothing was going to your journal. opening your journal now says so too, instead of saying "lost the connection to your journal".
- changing your phone or watch language or region settings no longer prevents moments from reaching your journal.
- on your apple watch, each moment now keeps the time zone it started in, even if you travel before it's done or it's recovered after a restart.
- when the clocks go back an hour, moments from the repeated hour on your watch now reach your journal. before, some of them could stay on your watch.
- links in your journal that lead to another website now open in your browser, including links that open in a new tab. before, tapping some of them did nothing.

## [2.0.6 (115)] - 2026-09-28

### Changed
- the device name under this device in settings now shows the name you gave your iphone or ipad, instead of its model and a four-character code.
- the confirmations for unpairing, forgetting your journal and pairing a new one now say where anything still waiting goes: to the journal you pair next.
- when your iphone or ipad can't reach your journal for 30 minutes, the status screen now says so, shows when it last got through, and offers "try again" and "pair again".
- the app no longer offers to delete a source. to stop location, pause it.

## [2.0.5 (110)] - 2026-09-25

### Fixed
- pairing with a journal at a public address now works from a network that only uses IPv6. before, pairing there stopped at "couldn't reach your journal".
- the location page now asks ios for permission when ios hasn't asked yet. before, it sent you to ios settings, where there was nothing to turn on yet.
- after you forget a journal, the solstone app no longer tries that journal's addresses when it connects to the next one, and notifications stay off until you turn them on again.
- sharing something that's already in your journal no longer shows up as needing attention with a block of code. it's marked as in your journal. when your journal turns something away, the item now says why in plain words instead of a block of code.
- the recent list on audio now updates when a recording reaches your journal, and shows each one by when it started and how long it ran instead of a code. screen now lists its recent recordings the same way. before you connect a journal, both say recordings will show up there once you do, instead of "couldn't load recent".
- your journal's mark now shows everywhere the app opens your journal, including from location and from an item on this device, and it comes back on its own after you reinstall the app.
- after you delete and reinstall the solstone app, it now tells you once that this device is still connected to your journal, and lets you stay connected or forget the journal.
- sending a test notification now tells you whether it went out to this device.
- when camera access is off for the solstone app, pairing now says so and offers a way to ios settings, instead of saying the camera is unavailable.
- wording and polish: the audio page calls a waiting recording a recording, not a location update, and the audio page and its home tile no longer repeat "on" while audio is on. once a journal is connected, the import and audio pages no longer say things stay on this device until you connect one. a file whose size isn't known no longer says "not provided", and rows in the list of what's on this device no longer show a red edge when you aren't swiping them.

## [2.0.5 (108)] - 2026-09-25

### Added
- you can now turn on notifications from your journal on your iphone or ipad, and send a test one, under notifications. your journal encrypts each one to that device's own key, and turning them off tells your journal to stop sending them.
- when your iphone or ipad can't reach your journal, the status screen now shows which addresses it tried and what happened with each one, saying how many more were tried if not all are shown. journal settings also lists your journal's addresses, whether it's using a relay, and which address you're connected through, under technical details.

### Fixed
- on your apple watch, while audio was on, the solstone card and complication switched to "the solstone app hasn't checked in" about ten minutes in, and stayed that way for most of every half hour. they now keep showing "on" for as long as audio is on.

## [2.0.5 (107)] - 2026-09-23

### Changed
- the solstone app on your iphone and ipad follows your light or dark setting again, and its background sun has a version for each. after sunset a warm glow stays in the corner, goes out in the middle of the night, and comes back before sunrise. on your apple watch, the sun now shows only while your wrist is down and the screen is dimmed, and raising your wrist or tapping the screen swaps it for the status and the start and stop button.

### Fixed
- the solstone app on your iphone or ipad now removes a recording only after every file has landed in your journal exactly as your device had it. if something doesn't match, the recording stays on your device and shows as needing attention.

## [2.0.4 (105)] - 2026-09-23

### Fixed
- this is a security fix. other apps and web pages on your iphone or ipad could reach your journal through the solstone app's connection to it, with the same access you have. now that connection only opens for requests carrying a key the solstone app makes each time it starts. if you haven't updated in a while, this is worth doing now.
- a link to an outside website inside your journal now opens in your browser instead of inside the app.
- pairing no longer waits about a minute on an address where your journal can't be reached before it tries the next one. it moves on after a few seconds.

## [2.0.4 (104)] - 2026-09-22

### Changed
- the solstone app now has a sun arc in its background that follows the time of day, on your iphone and ipad and on your apple watch. on your iphone and ipad the app now turns light by day and dark at night with it, instead of following your light or dark setting.
- on your apple watch, the running time now reads like 1h 25m, or 10s in its first minute, instead of a clock-style 85:00.
- the screen source on home is now a switch, like your other sources. it only shows on once your screen is actually being shared, and turning it on or off still goes through the ios screen-sharing sheet.
- the solstone app on your iphone and ipad now opens on a larger solstone mark.
- the "this device" page now shows the name this device uses when it pairs with your journal.

### Fixed
- if the app could not finish checking your journal's mark in time while connecting, it no longer completes pairing silently. it now lets you choose whether to continue or cancel.
- if you turned the microphone on when ios asked about sharing your screen, that sound never reached your journal. it does now, alongside the screen.
- the system ends screen sharing when your device locks, and the app kept saying screen was on. it now shows screen as off, and what you shared up to that moment still reaches your journal.
- screen on your iphone or ipad used to stop about ten minutes after you left the app, and the last stretch of screen before it stopped was thrown away. screen no longer stops on its own just because you left the app, and a cut-off stretch now reaches your journal up to its last second.
- audio on your apple watch now starts again after another app temporarily interrupts it. before, that interruption could end the moment even though you hadn't turned audio off.
- screen waiting to sync could appear under audio in status. it now appears under screen.
- pairing from a link no longer asks for camera access. that prompt only shows now when you actually choose to scan a code.
- pairing failures for a journal reachable from the internet no longer tell you to join the same wi-fi or blame your cellular connection. that advice only shows when a home network really is the reason pairing can't reach it.
- the pairing screen's title said "scan your pairing code" even on its paste tab, which is where a pairing link that failed lands you. the paste tab's title now says "paste your pairing link".
- opening a pairing link to a journal that couldn't be reached could leave the screen on "connecting…" and a spinner for about a minute. after about eight seconds it now adds "still trying to reach your journal."
- scanning a pairing code or pasting a pairing link used to leave the scan screen up, or a greyed-out button, for as long as it took to reach your journal. both now show "connecting…". if the attempt then fails, a scan lands you on the paste tab with the reason.
- scanning a code that wasn't a pairing link told you to "enter a valid pairing link", as if you had typed it in yourself. it now says "this doesn't look like a pairing link".
- opening your journal left the top of home showing above it. your journal now opens to the top of the screen, and the bar you tap to open it now lines up with the cards above it.
- your journal's fingerprint no longer shows as a plain row in journal settings. it's now under "technical details".

### Removed
- the watch no longer tries to send a notification to your wrist when intake stops unexpectedly. opening the solstone app on your watch still tells you why the last session ended.

## [2.0.3 (96)] - 2026-09-17

### Fixed
- after you stopped sharing your screen, turning it back on could say it could not start. it now starts sharing your screen again.

## [2.0.3] - 2026-09-16

### Fixed
- if you turned your screen source off on your iphone or ipad and then back on, it wouldn't start again, and nothing from that attempt reached your journal. it does now.
- pairing told you your journal's dashboard showed a pairing code. it does not. it now says to open the dashboard, go to the network app, and choose "pair a device".
- if this device and your journal were on different networks, pairing said you could switch the journal to private network to pair from anywhere. that was not true of pairing. those messages now say private network lets your devices reach your journal from anywhere, and the cellular failure no longer mentions it.
- the screen tile looked like a switch. it was not. it is now a button that shows what to tap before ios asks, then opens the system sheet. dismissing that sheet no longer leaves screen stuck waiting.
- if the camera became unavailable while you were pointing it at a pairing code, the scan screen stayed up. it now offers paste instead.

## [2.0.2] - 2026-09-16

### Fixed
- if audio from your iphone or ipad stopped partway through, that moment could still land in your journal as if it had finished, with nothing playable in it. the unfinished audio is now deleted instead: a moment that held only that audio no longer reaches your journal, and one that also held location or screen arrives without the audio. thanks to @dvanduzer, who diagnosed it.
- if the solstone app on your iphone or ipad restarted just as audio was starting, that moment could be discarded before it ever reached your journal. the moment now waits for its audio, and reaches your journal if the audio starts.
- while your iphone or ipad is connected to your journal over your local network, sending a lot at once no longer drops the connection partway through.

## [2.0.1 (91)] - 2026-09-14

### Changed
- the paused mark on your apple watch is now a single dash instead of two bars.
- while audio is on, your apple watch does less in the background: its watch-face card refreshes when audio starts or stops rather than each time it checks in, and its timer only runs while the screen is awake.

### Fixed
- once audio from your watch had reached your iphone and was only waiting on confirmation, the watch row could still say it was on your watch and to keep your watch nearby. it now reads as confirming with your iphone.
- if your journal stopped opening from the app with "couldn't reach your journal" after the app had been open a while, this resolves it.
- a connection to your journal that dropped before it finished connecting no longer waits more than it should before trying again.

## [2.0.1] - 2026-09-11

### Added
- report a problem opens the support site with your app version, ios version and a short problem status included.

### Changed
- audio, location and screen now read ready to set up until you've first enabled them. declining microphone or location access during first setup also leaves that source ready to set up, with a way back to ios settings.

### Fixed
- web addresses and common device file paths no longer appear in error details from a network failure or a refused transfer.
- retry messages now say why a transfer is retrying, such as a timeout or a network problem.
- reopening the app on your apple watch now shows needs attention if the app stopped during a moment. it could previously open showing off and miss the wrist alert.

## [2.0.0] - 2026-09-10

### Added
- solstone has a layout of its own on ipad. your sources stay in a column down the left while whatever you open fills the rest of the window, and a menu bar carries keyboard shortcuts for moving between them. before, ipad ran the iphone screen stretched wide.
- widgets on your iphone home and lock screens: pick a source and see whether it's on and how much is waiting. control center gets a button to turn audio on and off and another that goes straight to your journal, and siri can turn audio on.
- the solstone card rises toward the top of your watch's smart stack while audio is on, so you can see it without going to look for it. the live activity on your iphone also has a layout made for your apple watch now. before, the watch built its own from the icon and timer, with nothing to say what it was.

### Changed
- the omi pendant is no longer supported. solstone doesn't connect to a pendant over bluetooth anymore, and no longer asks for bluetooth at all. if a pendant was one of your sources, it's gone from this release, though audio from it that was already waiting to sync still lands in your journal.
- the app on your home screen is called solstone now, on iphone, ipad and apple watch, and it carries a new icon.
- home is rebuilt around your sources: each one is a tile you can read at a glance, settings live in a drawer that slides in from the left, and your journal opens as a pane over it. solstone also follows your light or dark setting instead of always being light, works in landscape on iphone, and holds its layout at the largest text sizes.
- asking a question inside the app is gone, along with the notifications that came with it.
- sharing a large file onto this phone now keeps one copy on the phone, and solstone tells you when the phone cannot hold it. a file your journal turns away stays on the phone instead of disappearing.

### Fixed
- solstone no longer shows your journal as reachable when it isn't. an open connection was taken as proof your journal was still answering behind it, so one that had gone quiet could keep reading connected while nothing was moving. a single failed check now withdraws that, and a connection that is cycling reads connecting rather than claiming to be either up or down.
- a voice memo from your iphone plays back at its true length. a seven-second memo could land in your journal running three times longer than that.
- your watch retries while your iphone is in reach and restarts a transfer that stalls. the card on your watch face can also no longer get stuck reading audio on after solstone has stopped. **correction, 2026-10-31:** this entry previously said delivery stopped and audio was deleted after about twelve hours of trying. that timeout and deletion did not occur.

## [0.1.2] - 2026-08-02

### Added
- sol taps your wrist when the audio stops during a moment on your watch, and tells you what happened without making a sound. a moment is audio and location on the way to your journal.

### Changed
- sol won't start a moment on your watch unless it can take audio in. it used to be able to start on location alone, with no audio in it at all. if microphone access is off, sol says so instead of starting.
- the sol complication on your watch face carries the sol mark now, with a distinct shape for each state. it also says when sol hasn't checked in, which used to look identical to sol being off.

### Fixed
- a moment on your apple watch now ends when its audio stops, and your phone shows the watch as needing your attention. before, a moment could keep running after its audio had stopped and report itself as fine while it did, and your phone could then show the watch as "all caught up".
- sol stops showing your journal as reachable once the connection is gone. coming back to sol also re-checks the connection and reconnects if it needs to, so what's waiting no longer sits on a connection that quietly died in the background.
- two iphones no longer show up under the same name when you pair them with your journal.

## [0.1.1] - 2026-07-25

### Added
- sol now shows where what it has taken in on your apple watch is waiting on the way to your journal: on the watch, in transfer to your phone, or on your phone. it reports only what it can verify, and reading it doesn't cost your watch battery when there's a backlog behind it.

### Changed
- sol pbc will never host a journal, so the app no longer offers one. your journal lives on a computer you choose. a journal kept on the phone itself is marked coming later, and you can now see what asking sol is like before you've paired a journal at all.
- sol gets back to your journal sooner after a connection drops. it tries again quicker, and the wait between tries no longer stretches as long as it did.

### Fixed
- your phone stays paired with your journal through a rejection it can't confirm. sol gives up a pairing only when your journal itself says the pairing is gone; before, a repeated rejection on the way to your journal could unpair your phone on its own and leave you scanning a new code. a connection your journal turns away no longer leaves sol stuck instead of trying again, and when pairing does fail, sol names the reason: an address that isn't on your local network is refused before your phone connects to it, with wording that holds up on a VPN, and a dropped pairing connection has its own message instead of sharing one with a different failure.
- a journal address that's already secure is never quietly downgraded to an insecure one. the journal view also either opens your journal or tells you it didn't: a load that stalls now stops and says so instead of sitting on a blank screen, and a message about a load that timed out stays up instead of clearing itself while nothing is loading.
- the watch row now separates three things it used to blur: whether the watch app is installed, whether it's running, and whether it has anything to send. first-run watch setup walks you through getting it going, and "On This Phone" no longer reads as caught up before your phone has reached your journal even once.
- a long answer from sol arrives smoothly. it used to slow down and stutter the longer it got.

## [0.1.0] - 2026-07-12

### Added
- sol on iphone, in beta and reaching invited testers through TestFlight. sol adds what you say and where you are to your journal.
- your iphone pairs with your own journal, on a computer you choose. the phone doesn't hold your journal. it carries what sol has taken in until your journal has it.
- an apple watch app ships with sol on your phone, covered by the same release.
