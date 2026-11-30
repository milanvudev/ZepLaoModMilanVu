# 🌙 Zép Lào Mod của MilanVu

**Tweak Theos cho Zalo iOS** — bản port lấy cảm hứng từ [ZaloXposed](https://github.com/ElectroHeavenVN/ZaloXposed) (Android), viết lại hoàn toàn bằng Objective-C runtime cho `vn.com.vng.zingalo`.

> ⚠️ Chỉ dùng cho mục đích cá nhân, học tập. Yêu cầu phải có iPhone đã jailbreak (rootless / roothide / rootful).

---

## ✨ Tính năng

### 👻 Quyền riêng tư
| Tính năng | Mô tả |
|---|---|
| 🙈 Chặn "Đã xem" | Đọc tin thoải mái, người gửi không biết bạn đã xem |
| ⌨️ Ẩn "Đang nhập" | Soạn tin không bị lộ trạng thái đang gõ |
| 🔒 Mở khoá E2EE | Bật mã hoá đầu-cuối cho mọi cuộc trò chuyện, kể cả khi Zalo tắt mặc định |

### ↩️ Tin thu hồi & tin xóa
| Tính năng | Mô tả |
|---|---|
| 🛡️ Giữ tin bị thu hồi | Tin vẫn hiển thị trong khung chat dù người kia đã thu hồi |
| 📝 Hiện nội dung tin bị thu hồi/xóa | Nội dung được lưu tạm ngay trên máy bạn |
| 🏷️ Nhãn "đã thu hồi" | Hiện chữ nhỏ mờ trong khung tin được giữ lại, không làm rối giao diện |
| 🧍 Tuỳ chọn áp dụng cho tin do chính bạn thu hồi/xóa | Bật riêng nếu muốn giữ luôn cả tin của mình |
| 📜 Lịch sử tin bị thu hồi/xóa | Xem lại toàn bộ theo thời gian |
| 🧹 Quản lý: xoá đánh dấu, xoá cache tin nhắn, xem User ID | Vài công cụ dọn dẹp nhanh |

### 📞 Cuộc gọi
| Tính năng | Mô tả |
|---|---|
| 🔴 **Ghi âm cuộc gọi** | Trong lúc gọi hiện nút tròn nổi — nhấn để bắt đầu/dừng ghi. File `.wav` stereo lưu vào `Documents/ZaloRecordCall/` (**trái = giọng đối phương, phải = mic**), có ~2s đệm trước khi bạn nhấn |

### 🚫 Quảng cáo & theo dõi
| Tính năng | Mô tả |
|---|---|
| 🛑 Chặn quảng cáo | Chặn thẳng các máy chủ ads của Zalo |
| 🕵️ Tắt tracking | Không gửi log hành vi sử dụng về Zalo |
| 📡 Chặn log QoS | Bớt được một phần lưu lượng nền |
| 🔥 Tắt Firebase logging | Chặn luôn Crashlytics/Analytics |

### 🖼️ Ảnh, video, file & tự hủy
| Tính năng | Mô tả |
|---|---|
| 📷 Gửi ảnh **Original** mặc định | Tự chọn sẵn chất lượng gốc, khỏi bấm lại mỗi lần |
| 🎞️ Gửi video giữ nguyên gốc *(thử nghiệm)* | Can thiệp thẳng vào bước encode để video không bị ép xuống "HD" |
| 📦 Nâng giới hạn dung lượng gửi | Gửi file/ảnh vượt mức mặc định của Zalo |
| ⏳ Đặt thời gian tự hủy tin (TTL) | Tin tự biến mất sau khoảng thời gian bạn chọn |

### 🪟 Giao diện — Liquid Glass
| Tính năng | Mô tả |
|---|---|
| 💎 **Liquid Glass** cho bảng cài đặt | Ô menu, nút Thu gọn/Xong, từng hàng tính năng — tất cả dùng vật liệu kính trong suốt kiểu iOS 26, tự fallback sang nền mờ khi bật Reduce Transparency |
| 🫧 **Thanh tab nổi** *(thử nghiệm)* | Biến thanh `Tin nhắn / Danh bạ / Khám phá / Tường nhà / Cá nhân` thành viên thuốc nổi bo tròn, kính mờ, lơ lửng phía trên nội dung. Tự co thành nút tròn sau vài giây không chạm |
| 🔍 **Lens kính chọn tab** | Một viên kính capsule nằm dưới tab đang chọn, trượt theo bằng spring hơi overshoot khi bạn chuyển tab |
| 💧 Hiệu ứng "giọt nước" khi nhấn giữ | Nhấn giữ thanh tab rồi kéo: viên kính bám theo ngón tay, snap sang icon gần nhất, thả tay là chuyển tab luôn |
| 🖌️ Tuỳ chỉnh ảnh nền chat | Chọn ảnh từ thư viện, kéo & thu phóng để cắt vừa khung chat, hoặc quay lại ảnh nền mặc định |

### 🧰 Công cụ nâng cao
| Tính năng | Mô tả |
|---|---|
| 🔍 Quét class/method | Dò runtime của Zalo để tìm hàm có thể hook, phục vụ phát triển mod |
| 📄 Xem/chia sẻ kết quả quét | Xuất log ra để debug hoặc gửi báo lỗi |
| ⚙️ Sửa `rules.json` trực tiếp trong app | Chỉnh luật hook mà không cần build lại |
| 🧾 Xem log realtime | Theo dõi mọi hook đang chạy |

---

## 🛠️ Build & cài đặt

Repo build qua **GitHub Actions** (`.github/workflows/build.yml`, [Randomblock1/theos-action](https://github.com/Randomblock1/theos-action)), ma trận 3 scheme: `rootful` / `rootless` / `roothide` (rootless & roothide dùng chung `THEOS_PACKAGE_SCHEME=rootless` vì prefix `/var/jb` giống nhau).

1. Push lên `main` → đợi Actions xong (~5 phút).
2. Vào mục **Artifacts** của run → tải `ZepLaoModMilanVu-<scheme>` (file `.zip` chứa `.deb`).
3. Copy `.deb` vào máy → mở bằng **Sileo** → Confirm (tự nhận là upgrade khi version tăng).
4. Không dùng được package manager? Giải nén deb, copy `ZaloXposediOS.dylib` + `ZaloXposediOS.plist` vào `/var/jb/Library/MobileSubstrate/DynamicLibraries/` (rootless/roothide) hoặc `/Library/MobileSubstrate/DynamicLibraries/` (rootful) rồi respring.

---

## ⚠️ Lưu ý

- Các tính năng đánh dấu *(thử nghiệm)* có thể cần **thoát hẳn app** hoặc **quay lại màn hình chính** để áp dụng.
- **Thanh tab nổi**: nếu sau khi bật mà thanh không đổi, mở "Xem log" tìm dòng `tabbar floating ON/OFF` — nếu không có dòng nào nghĩa là chưa tìm thấy bar (Zalo đổi UI), gửi log để vá detect.
- **Ghi âm cuộc gọi**: file lưu trong `Documents/ZaloRecordCall/` của app Zalo — lấy qua Filza/iMazing. Cần bật "Ghi âm cuộc gọi" trong menu tweak; mic cần quyền ghi âm của Zalo.
- Đổi `rules.json` sai cú pháp có thể khiến mod không hook được gì — dùng chức năng "Xem log" để kiểm tra.
- Mod phụ thuộc vào cấu trúc nội bộ (private class/selector) của Zalo, nên **mỗi khi Zalo cập nhật phiên bản mới, một vài tính năng có thể cần vá lại**.

---

## 📜 Giấy phép

Dựa trên [ZaloXposed](https://github.com/ElectroHeavenVN/ZaloXposed) — phát hành theo **AGPL-3.0**.
