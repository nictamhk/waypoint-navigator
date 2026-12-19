# Stops Along — release candidate privacy audit

Source review of working tree at commit 4761c0a. The working tree contained pre-existing modifications. This is a factual drafting aid, not a verified account of provider retention. Source references below apply to all three languages. No runtime traffic capture or signed archive was inspected.

**English**  
The Privacy Policy is written in English. In case of discrepancies, the English version shall prevail.

## Findings

1. **Location.** The app requests When In Use permission and reads coordinates and location fixes for map positioning and route origins. Live driving enables continuous navigation-quality updates, including background updates with a visible system indicator. It requests When In Use, and accepts existing Always authorization; no Always request was found. Updates stop when the last navigation fix stream terminates. Reduced accuracy is supported by the system; a temporary full-accuracy API exists in the library, but its actual invocation and purpose configuration need verification. [1]
2. **Apple services.** MapKit searches send typed address queries and, when available, a visible or user-centered search region. Directions send leg endpoints, driving preferences and sometimes departure time; responses include geometry, distance and expected travel time. Core Location reverse geocoding sends coordinates and optionally a preferred locale to Apple’s service; the app also requests English/French names and time zones. Map rendering may request map content. Exact OS-generated fields, Apple retention and caching are not controlled by this code. [2]
3. **OpenStreetMap / Overpass.** On cache misses the app POSTs a feature query to overpass-api.de. It contains route corridor coordinates rounded to six decimals, search radii and requested feature types, and a fixed app user-agent. These coordinates can reveal planned travel. Queries may be served from cache instead. OpenStreetMap is the data source, not necessarily the request recipient. The server also receives ordinary network metadata such as IP address. No retention period for the operator is established here. [3]
4. **OpenPlanetData.** Regional cache downloads use HTTP byte ranges against a planet archive on download.openplanetdata.com. Range offsets and ETag validators are transmitted, not an explicit latitude/longitude field. Selected ranges can indirectly reveal geographic interest. The host sees network metadata. The ephemeral session disables URL cache; downloaded feature data is separately saved locally. [4]
5. **Weather.** The passenger panel requests Open-Meteo current temperature and weather code with latitude and longitude from the latest session fix or the first route waypoint as fallback, plus Celsius and automatic timezone parameters. It repeats after 600 seconds while the task runs. Coordinates are not explicitly rounded. This is external transmission even without a developer backend. Provider retention and terms require confirmation. [5]
6. **Local records.** Application Support contains waypoint-network.sqlite3 with saved routes, waypoint names and coordinates, plans and geometry, departure times, run start/end and status, stop visits, delays, progress and resume context. A run_track_points table exists, but no production insertion was found in the reviewed Swift source. Do not claim continuous GPS track storage on that evidence alone. Recent routes are capped at 24. Legacy JSON may be renamed with a .migrated suffix and retained. Settings use UserDefaults. [6]
7. **Retention and deletion.** Trip deletion removes associated visits, track rows, identity and run, and unreferenced plans; active trips cannot be deleted. Route deletion is available in the library. Ending a drive deletes its resume record; interrupted recovery expires after 24 hours from last save when checked. History and routes have no observed automatic expiry. OSM cache entries have a 30-day lifetime, size-based eviction and a manual Clear Cache control. Cache database is excluded from backup on a best-effort basis. Deletion does not establish secure erasure or removal from backups or third-party logs. [7]
8. **Speech and diagnostics.** AVSpeechSynthesizer receives announcement text and a selected system voice, including stop names as applicable. No app-level audio recording or speech upload was found. Voice provisioning and any OS processing require separate verification. OSLog Logger is used for drive storage, activity and cache events. No dedicated analytics, advertising or crash SDK was found in the inspected package and source. System diagnostics and Apple’s optional sharing may still occur; verify distribution settings and logs. [8]
9. **Submission.** Background modes list location, audio and fetch. The location usage string still names Waypoint Navigator and describes map/origin use only; review it for background navigation and localization. No entitlement or PrivacyInfo.xcprivacy file was found in the repository. Inspect the signed archive and generated privacy report, including required-reason APIs such as UserDefaults and any file timestamp/disk APIs actually used. The widget uses ActivityKit/WidgetKit system presentation. Verify entitlements and payloads in the final build. [9]

### Disclosure decisions and open questions
Apple distinguishes collection from purely on-device processing. For App Store labels, evaluate whether data sent off-device is retained longer than needed to service a real-time request, including by third-party partners. Precise location is a candidate for mapping, geocoding, weather and route queries. Search text may qualify as search history or other user content depending on use and retention. Assess identifiers, diagnostics and usage data only where actual collection is established. Determine linkage to identity and purposes per provider. No evidence of cross-app tracking was found; confirm provider practices before answering tracking questions.

Confirm provider retention, IP/request logs, contractual uses and any onward sharing; validate weather visibility and network traffic on a release device; inspect the archived entitlements, manifests, system logs, backup behavior and deletion paths. Confirm developer support channels, policy contact, effective date and jurisdiction before publishing. No proprietary backend was found in the reviewed network calls, which does not establish absence of collection.

## Références françaises

La politique de confidentialité est rédigée en anglais. En cas de divergence, la version anglaise prévaut.

1. **Localisation.** L’app demande l’autorisation pendant l’utilisation et lit les positions pour afficher la carte et définir le départ. La conduite active des mises à jour continues en arrière-plan avec indicateur système. Une autorisation « Toujours » existante est acceptée, sans demande explicite observée. Le flux s’arrête lorsque son dernier consommateur se termine. Vérifier l’usage de la précision temporaire.
2. **Apple.** Les recherches transmettent le texte et éventuellement la zone de recherche. Les itinéraires transmettent les points de départ et d’arrivée, les préférences et parfois l’heure de départ. Le géocodage transmet des coordonnées et éventuellement une langue. Les cartes peuvent charger des données réseau. La conservation par Apple et les champs système exacts restent à confirmer.
3. **Overpass.** En cas d’absence de cache, une requête POST transmet les coordonnées du corridor à six décimales, les rayons, les catégories et un identifiant fixe de l’app à overpass-api.de. Ces données peuvent révéler un trajet. Le serveur reçoit aussi les métadonnées réseau, dont l’adresse IP. La durée de conservation est inconnue.
4. **OpenPlanetData.** Les téléchargements utilisent des plages d’octets et des validateurs ETag, sans champ explicite de latitude ou longitude. Les plages peuvent révéler indirectement une zone. L’adresse IP est visible au serveur. Les données géographiques téléchargées sont enregistrées localement.
5. **Météo.** Le panneau passager envoie à Open-Meteo la position actuelle ou, à défaut, le premier point du trajet, avec les paramètres météo et de fuseau horaire. La requête se répète toutes les 600 secondes pendant la tâche. La conservation doit être confirmée.
6. **Stockage.** SQLite conserve routes, noms, coordonnées, géométrie, horaires, trajets effectués, visites, retards, progression et contexte de reprise. Une table de traces existe sans insertion trouvée dans le code de production. Les routes récentes sont limitées à 24. Des fichiers JSON migrés peuvent subsister. Les préférences utilisent UserDefaults.
7. **Suppression.** La suppression d’un trajet terminé efface ses enregistrements associés et les plans non référencés. Les routes sont supprimables dans la bibliothèque. La fin de conduite efface la reprise, qui expire après 24 heures lors de la vérification. Aucune expiration automatique des historiques ou routes n’a été observée. Le cache OSM expire après 30 jours, avec éviction selon la taille et effacement manuel. Les sauvegardes et journaux externes peuvent subsister.
8. **Voix et diagnostics.** AVSpeechSynthesizer reçoit le texte et la voix système. Aucun enregistrement ni envoi audio par l’app n’a été trouvé. Des journaux OSLog existent pour le stockage, les activités et le cache. Aucun SDK dédié d’analyse, publicité ou crash n’a été trouvé. Les diagnostics système et la fourniture des voix restent à vérifier.
9. **Publication.** Les modes d’arrière-plan sont location, audio et fetch. Le texte d’autorisation mentionne l’ancien nom et décrit seulement la carte et le départ. Aucun fichier d’entitlements ni manifeste de confidentialité n’a été trouvé dans le dépôt. Vérifier l’archive signée, les API à justification obligatoire et les données d’activité système.

Pour les fiches App Store, vérifier la conservation hors appareil par chaque partenaire, les données de localisation précise, les recherches, les finalités, le lien à l’identité et le suivi. Aucun suivi inter-apps n’a été observé. Confirmer les journaux des fournisseurs, les sauvegardes, le contact et la date d’effet avant publication. Les références et liens ci-dessous s’appliquent également à cette version.

## 繁體中文

隱私權政策以英文撰寫。如有任何歧異，概以英文版本為準。

1. **位置。** App 要求「使用 App 期間」位置權限，以顯示地圖位置及設定路線起點。即時駕駛會持續取得導航位置，包括在背景更新，並顯示系統指示。程式接受既有的「永遠」授權，未發現主動要求此授權。最後一個位置串流結束時會停止更新。暫時精確定位功能的實際使用及用途設定仍須確認。
2. **Apple 服務。** 搜尋會傳送輸入的地址文字及可用的搜尋範圍。路線規劃傳送各路段端點、駕駛偏好及有時的出發時間。反向地理編碼傳送座標及可能的語言設定。地圖亦可能下載內容。Apple 的保存期限與系統傳送欄位仍須確認。
3. **Overpass。** 未命中快取時，POST 請求會向 overpass-api.de 傳送小數點後六位的路線走廊座標、搜尋半徑、地物類別及固定 App 識別字串。這些資料可能揭示行程。伺服器亦可看到 IP 等網路資訊。營運者保存期限未知。
4. **OpenPlanetData。** 區域下載透過 HTTP 位元組範圍及 ETag 驗證碼取得資料，未明確傳送經緯度欄位。範圍可能間接透露地理興趣，伺服器可見 IP。下載的地理資料另存於裝置。
5. **天氣。** 乘客面板將目前位置或第一個路線點的經緯度及天氣、時區參數傳送至 Open-Meteo。工作執行期間每 600 秒重複請求。供應商保存情況須確認。
6. **本機資料。** SQLite 儲存路線、地點名稱與座標、幾何線形、時間表、行程起訖、停站、延誤、進度與復原狀態。雖有軌跡資料表，正式程式碼中未找到寫入操作。最近路線上限為 24 筆。遷移後的 JSON 可能保留。偏好設定使用 UserDefaults。
7. **保留及刪除。** 刪除已結束行程會移除相關記錄及無其他參照的計畫。路線可在路線庫介面刪除。結束駕駛會刪除復原記錄，未完成行程的復原期限為最後儲存後 24 小時，於檢查時處理。未發現歷史或路線自動到期機制。OSM 快取期限為 30 天，亦可依容量清除或手動清除。備份及第三方日誌可能仍保留資料。
8. **語音及診斷。** AVSpeechSynthesizer 接收公告文字及系統語音選擇。未發現 App 錄音或上傳音訊。OSLog 記錄儲存、活動及快取事件。未發現專用分析、廣告或當機回報 SDK。系統診斷與語音供應方式仍須確認。
9. **提交。** 背景模式包括位置、音訊及 fetch。位置權限文字仍使用舊名稱，僅描述地圖及起點用途。儲存庫未發現 entitlement 或隱私清單檔案。應檢查簽署封存、必要理由 API 及系統活動資料。

App Store 標籤須依各供應商的裝置外保存情況，評估精確位置、搜尋資料、用途、身分連結及追蹤。未發現跨 App 追蹤證據。發布前應確認供應商日誌、備份、聯絡方式及生效日期。以下來源亦適用於本版本。

## Source references

Paths are relative to the repository root.

[1] waypoint-navigator/LocationManager.swift:10–16,42–62,76–84; NavigationCore/Sources/NavigationCore/Location/CoreLocationService.swift:16–20,35–51,57–70,93–119,135–147; waypoint-navigator/DriveSessionModel.swift:562–570.

[2] waypoint-navigator/WaypointMapView.swift:735–748; waypoint-navigator/HomeNetworkSearch.swift:208–220; waypoint-navigator/RouteViewModel.swift:2309–2334; NavigationCore/Sources/NavigationCore/Routing/DirectionsProviding.swift:35–55; waypoint-navigator/AddressResolver.swift:47–67,89–110,112–145; waypoint-navigator/RoadTripMapKitSearch.swift:21–47.

[3] NavigationCore/Sources/NavigationCore/Routing/OSMFeatureProvider.swift:21–29,110–131,334–358,450–460.

[4] NavigationCore/Sources/NavigationCore/Routing/OpenPlanetData.swift:4–8,59–95,110–120.

[5] waypoint-navigator/PassengerPanel.swift:55,166–191.

[6] waypoint-navigator/RouteDatabase.swift:6–12,52–74; waypoint-navigator/RouteDatabaseSchema.swift:240–274; waypoint-navigator/DriveHistoryStore.swift:105–130,149–171; waypoint-navigator/RouteDatabase.swift:291–315; waypoint-navigator/DrivePreferences.swift:129–186.

[7] waypoint-navigator/TripHistoryStore.swift:226–244; waypoint-navigator/TripHistoryView.swift:523–529; waypoint-navigator/RouteLibraryView.swift:96–100,398–405; waypoint-navigator/DriveHistoryStore.swift:22,197–201,219–223; NavigationCore/Sources/NavigationCore/Routing/OSMAreaCache.swift:124; NavigationCore/Sources/NavigationCore/Storage/OSMCacheStore.swift:7–19,33–38,139–144,246–256; waypoint-navigator/SettingsView.swift:209,225–237.

[8] waypoint-navigator/AudioPlaybackController.swift:9–51; waypoint-navigator/DriveSessionModel.swift:39; waypoint-navigator/LiveActivityManager.swift:12; waypoint-navigator/OSMCachePrefetcher.swift:13.

[9] Configuration/Waypoint.plist:5–22; Configuration/DriveWidget.plist:2–3; waypoint-navigator.xcodeproj/project.pbxproj:662–667,700–705,816–818; NavigationCore/Package.swift:1–20; DriveActivityShared/DriveActivityAttributes.swift; DriveWidget/DriveWidget.swift.

### External guidance
[Apple App privacy details](https://developer.apple.com/app-store/app-privacy-details/)
[Apple privacy manifests](https://developer.apple.com/documentation/bundleresources/privacy-manifest-files)
[Apple required reason APIs](https://developer.apple.com/documentation/bundleresources/describing-use-of-required-reason-api)

## Disclosure decision notes — translations

### Français
Apple définit la collecte comme une transmission hors appareil permettant au développeur ou à ses partenaires d’accéder aux données au-delà du temps nécessaire au traitement immédiat. Évaluer la localisation précise pour les cartes, le géocodage, la météo et les requêtes de trajet. Les textes recherchés peuvent relever de l’historique de recherche ou du contenu utilisateur selon leur usage et leur conservation. Déclarer les identifiants et diagnostics uniquement si leur collecte est établie. Déterminer pour chaque partenaire la finalité et le lien à l’identité. Confirmer les usages contractuels, les transferts ultérieurs et les durées de journalisation. Vérifier sur appareil les requêtes et la visibilité du panneau météo, ainsi que les entitlements, sauvegardes et parcours de suppression de l’archive finale. Confirmer le contact et la date d’effet de la politique.

### 繁體中文
Apple 將收集定義為資料傳出裝置後，開發者或合作夥伴可在完成即時請求所需時間以外繼續存取。應評估地圖、地理編碼、天氣及路線請求中的精確位置。搜尋文字依用途與保存情況，可能屬搜尋記錄或使用者內容。僅在確認實際收集時申報識別碼及診斷資料。逐一確認合作夥伴的用途及身分連結、合約用途、轉交情況及日誌保存期限。應在裝置上驗證請求、天氣面板顯示條件、最終封存的權限、備份及刪除流程。發布前確認政策聯絡方式及生效日期。
