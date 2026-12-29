# Stops Along App Store screenshot capture

Gather **24 original PNGs**, eight per localization, for the Stops Along App Store gallery. The locations below describe the trip or map shown in the app and guide the choice of background photography for the later layout. Deliver the raw app and system captures at native resolution.

## Set up the capture

1. Open `waypoint-navigator.xcodeproj` and run the `waypoint-navigator` scheme on a dedicated iPhone 17 Pro simulator for 01–06. Use a physical iPhone running iOS 26 or later for 07–08. Save every capture at its native resolution. The iPhone 17 Pro simulator produces 1206 × 2622 portrait images. Keep the build, phone appearance, and text size consistent. Use a clean lock-screen wallpaper and a consistent status-bar time. [Apple’s screenshot specifications](https://developer.apple.com/help/app-store-connect/reference/app-information/screenshot-specifications)
2. Set the phone language and region for each pass so the app and system surfaces agree. Use English (Canada) for EN, French (Canada) for FR, and Traditional Chinese (Hong Kong) for ZH as the working locale. The project also has a `zh-Hant` localization. Record the actual app and system locales in the capture log. Check the Passenger View’s announcement language separately because it can cycle through the route’s configured languages.
3. Complete onboarding and location prompts. Use simulated locations and routes on the capture device. Reuse `StopsAlong_GareCentrale_to_GareAutocars_XcodeReplay.gpx` for the Montréal pilot if it matches the selected route. Record each route’s start, destination, next stop, and replay position so the paired shots can be reproduced.

## Capture matrix

| # | Screen | EN | FR | ZH | State to capture |
|---|---|---|---|---|---|
| 01 | Driver’s View | Toronto | Montréal | Toronto | Active drive between stops. Show the route, current position, and next stop. |
| 02 | Passenger View | Toronto | Montréal | Toronto | Switch views within the trip from 01. Use the same next stop and approximately the same progress. Show the upcoming stops if visible. |
| 03 | Automatic Route Builder | Vancouver | Québec (city) | Vancouver | Open Planner in Automatic mode. Show the generated route with endpoints and suggested stops after the map loads. |
| 04 | Home | Winnipeg | Ottawa | Calgary | Set the simulated location to the assigned city. Show a populated Home screen with relevant local content. |
| 05 | Trip Journal | Location-neutral | Location-neutral | Location-neutral | Open Journal and show a completed sample trip with visible trip details. A completed run from 01–02 can supply the data. This slide has no assigned city background. |
| 06 | Road Trip Mode | Calgary → Edmonton | Québec → Saguenay | Toronto → Montréal | Show the generated intercity route in Road Trip mode. Frame both endpoints and enough of the route to show the spaced stops. |
| 07 | CarPlay | Ottawa | Trois-Rivières | Toronto | Start an active drive and capture its Live Activity on the CarPlay Dashboard. |
| 08 | Live Activity | Ottawa | Trois-Rivières | Toronto | Lock the iPhone during the same drive as 07 and capture the Live Activity with the same next stop. |

## Capture and deliver

- Pilot FR 01–02 and one 07–08 pair first. Verify that both pairs tell a consistent story and that the next stop is easy to read. For 07, connect the physical iPhone over USB to Apple’s standalone CarPlay Simulator for Mac, included in Additional Tools for Xcode. Open the Dashboard and start a drive on the phone. For 08, capture the Lock Screen on that iPhone during the same drive. Log any unavailable capture and its blocker. [Apple’s CarPlay Live Activity guidance](https://developer.apple.com/videos/play/wwdc2025/216/?time=307)
- Use Simulator’s Save Screen command or `xcrun simctl io <device-udid> screenshot <output.png>` for 01–06. Capture the CarPlay display itself for 07 and use the physical iPhone’s screenshot controls for 08. Save the actual app or system view with loaded maps, readable text, and sample data. Keep any onboarding previews in a reference folder if they are needed for troubleshooting.
- Save one selected PNG per row under `AppStoreScreenshots/raw/en-CA/`, `AppStoreScreenshots/raw/fr-CA/`, and `AppStoreScreenshots/raw/zh-HK/`. Name files `01-driver-view.png` through `08-live-activity.png` with the matching feature name. Keep the row numbers as asset IDs so the gallery can be reordered during layout.
- Deliver the PNGs and a short capture log with the build, device, locale, route or map location, replay position where applicable, and any deviations or missing shots. Check for eight files per locale, matching trip details within each pair, readable labels, and complete map rendering. Keep backgrounds, captions, and device frames for the later layout.
