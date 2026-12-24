#ifndef RUNNER_CLIPBOARD_SERVICE_H_
#define RUNNER_CLIPBOARD_SERVICE_H_

#include <flutter/binary_messenger.h>
#include <flutter/encodable_value.h>
#include <flutter/method_channel.h>

#include <windows.h>

#include <array>
#include <memory>
#include <string>
#include <vector>

// Bridges the Win32 clipboard to Dart over the
// "clipboard_companion/win_clipboard" method channel.
//
// Dart -> native methods:
//   readClipboard -> {type: 'text'|'image', text?, bytes?, format: 'png'|'dib'} | null
//     (null too when the source app marked the content private)
//   writeText {text}
//   writeImage {png: bytes, dib: bytes}
// Native -> Dart: clipboardChanged (fired on WM_CLIPBOARDUPDATE).
class ClipboardService {
 public:
  ClipboardService(flutter::BinaryMessenger* messenger, HWND window);
  ~ClipboardService();

  // Forwards WM_CLIPBOARDUPDATE to Dart.
  void NotifyClipboardChanged();

 private:
  void HandleMethodCall(
      const flutter::MethodCall<flutter::EncodableValue>& call,
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result);

  flutter::EncodableValue ReadClipboard();
  bool WriteText(const std::string& utf8_text);
  bool WriteImage(const std::vector<uint8_t>& png_bytes,
                  const std::vector<uint8_t>& dib_bytes);

  bool OpenClipboardWithRetry();

  // Whether the source app asked clipboard managers to leave the current
  // content alone, as password managers do. The clipboard must be open. The WPF
  // app applies the same rule in ClipboardPrivacy.cs.
  bool IsClipboardPrivate() const;

  HWND window_;
  UINT png_format_;
  // Any data in one of these formats means "not for clipboard monitors".
  std::array<UINT, 2> exclusion_formats_;
  // These hold a DWORD: zero means "keep out of the history" and "do not sync
  // to other devices". This app does both, so either one excludes the content.
  std::array<UINT, 2> permission_formats_;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> channel_;
};

#endif  // RUNNER_CLIPBOARD_SERVICE_H_
