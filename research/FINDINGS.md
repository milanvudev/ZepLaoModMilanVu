# ZepLaoMod iOS — Reverse Engineering Findings

Nguồn dữ liệu: `zx_dump.jsonl` — dump runtime Objective-C metadata của Zalo iOS
(bundle `vn.com.vng.zingalo`, bản mới nhất, iOS 15.5, iPhone 12 mini) qua Frida
(spawn-suspend → attach → resume, vì attach vào process đang chạy bị timeout do
anti-debug). Script: `dump_objc.js`.

Tổng: 71.219 class; dump gồm ~20k class khớp filter + 1.208 class có method
chứa keyword (seen/typing/ttl/recall/undo/e2ee/expire/doh/firebase/qos).

## Verify rules hiện có (ZXHookEngine.m v10)

26/26 rules PASS: class tồn tại, selector tồn tại, cờ `classMethod` đúng.

## E2EE — port từ EnableE2EEHook (Android)

Android dùng DexKit tìm method boolean chứa string `ENABLE_ENTRY_POINT_E2EE_GROUP_`
và `E2EE_ALLOW_STRANGER`. Trên iOS tương đương là các getter trên singleton
`E2EEChatFlowManager` (`+shared`, `+sharedE2EEChatFlowManager`) và model
`E2EEServerSetting` / `E2EEDefaultSetting`.

Đã thêm 9 rules (config key `enable_e2ee`, mặc định TẮT) vào ZXHookEngine.m v11:

- `E2EEChatFlowManager`: `isEnableE2ee`, `isEnableE2eeSingle`,
  `isEnableE2eeSingleByDefault`, `isEnableE2eeGroup` → return 1
- `E2EEServerSetting`: `enableSingle`, `allowStranger`, `enableGroup`,
  `enableGroupEntryPoint` → return 1
- `E2EEDefaultSetting`: `enable` → return 1

Ứng viên bổ sung nếu cần sau: `E2EEChatFlowManager -_canAutoEnableE2eeSingleWithUserId:`,
`-isSupportedE2eeWithChatEntity:`, `E2EEServerSetting -isBeta`,
`E2EEChatFlowManager -isOnE2eeWithThread:messageType:`.

Lưu ý: ép E2EE chỉ đổi flag phía client; server vẫn quyết định session thật.
Nếu máy nhận không hỗ trợ E2EE, tin có thể không gửi được — vì vậy mặc định TẮT.

## Android hooks chưa port (ứng viên từ dump)

| Android hook | Ghi chú iOS |
|---|---|
| DisableDohHook (`NativeSocket.nativeSetDohUrl`) | Chưa tìm thấy class tương đương trong dump; Zalo iOS dùng native socket, DoH config có thể nằm trong C++/framework riêng. URLProtocol (ZXNetwork) đã chặn được phần lớn. |
| HideAdsHook / DisableZaloTrackingHook / DisableFirebaseLoggingHook | Đã cover qua ZXNetwork URL fragments + rule `firebase_analytics_log` |
| TTLHook | Đã có `attachTTLValueForMessageIfNeed:` + `getMaxFileSizeWithPickerQuality:` |
| DefaultOriginalQualityHook | Đã có `picker_open_original`, `can_upload_original`, `enable_send_original` |
| UnlockZCloudHook | Đã có `zCloudFileLimitInBytes`, `zcloud_file_limit` |
| CustomCallRingtone, RestoreProfileMusic, RestoreGoogleDriveBackup, FakeAdmin/FakeOwner, EnableLabel, EnableSetNicknameInGroup, UnlockZStyle, HideFullscreenEffects, EnableShareHiddenStickerPack, minichat/chat-head, AmoledTheme, custom menus | Chưa khảo sát sâu; class liên quan đã có trong dump (vd `CommFeatureBusiness.Sticker*`, `ZChannel.ZCHThemeSettingCellViewModel`, `LTCallLogger`) — cần phân tích method cụ thể từng feature |

## Cách chạy lại dump

1. Trên PC: `pip install frida-tools` (đã cài frida 17.28.1, khớp frida-server).
2. Trên iPhone: chạy `frida-server -l 0.0.0.0:27042` (đã có sẵn `/usr/sbin/frida-server`).
3. `python3 run_dump.py` — spawn `vn.com.vng.zingalo` suspended, attach, resume,
   chờ ~12s cho dyld, load `zx_dump.js`, file kết quả ở
   `<DataContainer>/tmp/zx_dump.jsonl`.
4. Lấy DataContainer UUID: `grep -rl zingalo /var/mobile/Containers/Data/Application/*/Library/Preferences/`
   hoặc tìm thư mục chứa `Documents/LogSocket/events.txt`.

Lưu ý: attach vào Zalo đang chạy bị timeout (anti-frida); phải spawn-suspend.
