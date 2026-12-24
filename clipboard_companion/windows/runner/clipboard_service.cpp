#include "clipboard_service.h"

#include <flutter/standard_method_codec.h>

#include <string>
#include <vector>

namespace {

std::string WideToUtf8(const std::wstring& wide) {
  if (wide.empty()) {
    return std::string();
  }
  int size = ::WideCharToMultiByte(CP_UTF8, 0, wide.data(),
                                   static_cast<int>(wide.size()), nullptr, 0,
                                   nullptr, nullptr);
  std::string utf8(size, '\0');
  ::WideCharToMultiByte(CP_UTF8, 0, wide.data(),
                        static_cast<int>(wide.size()), utf8.data(), size,
                        nullptr, nullptr);
  return utf8;
}

std::wstring Utf8ToWide(const std::string& utf8) {
  if (utf8.empty()) {
    return std::wstring();
  }
  int size = ::MultiByteToWideChar(CP_UTF8, 0, utf8.data(),
                                   static_cast<int>(utf8.size()), nullptr, 0);
  std::wstring wide(size, L'\0');
  ::MultiByteToWideChar(CP_UTF8, 0, utf8.data(),
                        static_cast<int>(utf8.size()), wide.data(), size);
  return wide;
}

// Copies the contents of a clipboard HGLOBAL into a byte vector.
bool ReadGlobalBytes(HANDLE handle, std::vector<uint8_t>* out) {
  const void* data = ::GlobalLock(handle);
  if (data == nullptr) {
    return false;
  }
  SIZE_T size = ::GlobalSize(handle);
  out->assign(static_cast<const uint8_t*>(data),
              static_cast<const uint8_t*>(data) + size);
  ::GlobalUnlock(handle);
  return true;
}

// CF_UNICODETEXT |bytes| (the whole global block) up to the first NUL. Another
// process owns the block, so a missing terminator must end the text at the end
// of the block rather than being read past.
std::wstring DecodeUnicodeText(const std::vector<uint8_t>& bytes) {
  std::wstring text(bytes.size() / sizeof(wchar_t), L'\0');
  memcpy(text.data(), bytes.data(), text.size() * sizeof(wchar_t));
  size_t terminator = text.find(L'\0');
  if (terminator != std::wstring::npos) {
    text.resize(terminator);
  }
  return text;
}

// Reads clipboard |format| into |out|. The clipboard must be open. Returns
// false when the format is missing, unreadable or empty.
bool ReadClipboardFormat(UINT format, std::vector<uint8_t>* out) {
  if (format == 0 || !::IsClipboardFormatAvailable(format)) {
    return false;
  }
  HANDLE handle = ::GetClipboardData(format);
  return handle != nullptr && ReadGlobalBytes(handle, out) && !out->empty();
}

// Allocates an HGLOBAL holding |bytes| for SetClipboardData. Returns nullptr
// on failure; ownership passes to the clipboard on success.
HGLOBAL AllocGlobalBytes(const void* bytes, size_t size) {
  HGLOBAL handle = ::GlobalAlloc(GMEM_MOVEABLE, size);
  if (handle == nullptr) {
    return nullptr;
  }
  void* data = ::GlobalLock(handle);
  if (data == nullptr) {
    ::GlobalFree(handle);
    return nullptr;
  }
  memcpy(data, bytes, size);
  ::GlobalUnlock(handle);
  return handle;
}

const std::vector<uint8_t>* ByteArgument(const flutter::EncodableMap& args,
                                         const char* key) {
  auto it = args.find(flutter::EncodableValue(key));
  if (it == args.end()) {
    return nullptr;
  }
  return std::get_if<std::vector<uint8_t>>(&it->second);
}

}  // namespace

ClipboardService::ClipboardService(flutter::BinaryMessenger* messenger,
                                   HWND window)
    : window_(window),
      png_format_(::RegisterClipboardFormatW(L"PNG")),
      exclusion_formats_{
          ::RegisterClipboardFormatW(
              L"ExcludeClipboardContentFromMonitorProcessing"),
          ::RegisterClipboardFormatW(L"Clipboard Viewer Ignore")},
      permission_formats_{
          ::RegisterClipboardFormatW(L"CanIncludeInClipboardHistory"),
          ::RegisterClipboardFormatW(L"CanUploadToCloudClipboard")} {
  channel_ = std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
      messenger, "clipboard_companion/win_clipboard",
      &flutter::StandardMethodCodec::GetInstance());
  channel_->SetMethodCallHandler([this](const auto& call, auto result) {
    HandleMethodCall(call, std::move(result));
  });
  ::AddClipboardFormatListener(window_);
}

ClipboardService::~ClipboardService() {
  ::RemoveClipboardFormatListener(window_);
  channel_->SetMethodCallHandler(nullptr);
}

void ClipboardService::NotifyClipboardChanged() {
  channel_->InvokeMethod("clipboardChanged", nullptr);
}

void ClipboardService::HandleMethodCall(
    const flutter::MethodCall<flutter::EncodableValue>& call,
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
  if (call.method_name() == "readClipboard") {
    result->Success(ReadClipboard());
    return;
  }

  const auto* args = std::get_if<flutter::EncodableMap>(call.arguments());
  if (call.method_name() == "writeText") {
    const std::string* text = nullptr;
    if (args != nullptr) {
      auto it = args->find(flutter::EncodableValue("text"));
      if (it != args->end()) {
        text = std::get_if<std::string>(&it->second);
      }
    }
    if (text == nullptr) {
      result->Error("bad_args", "writeText requires a 'text' string");
      return;
    }
    if (WriteText(*text)) {
      result->Success();
    } else {
      result->Error("clipboard_error", "Could not write text to clipboard");
    }
    return;
  }

  if (call.method_name() == "writeImage") {
    const std::vector<uint8_t>* png =
        args != nullptr ? ByteArgument(*args, "png") : nullptr;
    const std::vector<uint8_t>* dib =
        args != nullptr ? ByteArgument(*args, "dib") : nullptr;
    if (png == nullptr || dib == nullptr) {
      result->Error("bad_args", "writeImage requires 'png' and 'dib' bytes");
      return;
    }
    if (WriteImage(*png, *dib)) {
      result->Success();
    } else {
      result->Error("clipboard_error", "Could not write image to clipboard");
    }
    return;
  }

  result->NotImplemented();
}

bool ClipboardService::OpenClipboardWithRetry() {
  // Another process may hold the clipboard briefly right after a copy.
  for (int attempt = 0; attempt < 5; ++attempt) {
    if (::OpenClipboard(window_)) {
      return true;
    }
    ::Sleep(10);
  }
  return false;
}

bool ClipboardService::IsClipboardPrivate() const {
  for (UINT format : exclusion_formats_) {
    if (format != 0 && ::IsClipboardFormatAvailable(format)) {
      return true;
    }
  }
  for (UINT format : permission_formats_) {
    if (format == 0 || !::IsClipboardFormatAvailable(format)) {
      continue;
    }
    // A flag that cannot be read counts as "no": the source app did mark this
    // content.
    std::vector<uint8_t> bytes;
    DWORD permitted = 0;
    if (ReadClipboardFormat(format, &bytes) && bytes.size() >= sizeof(DWORD)) {
      memcpy(&permitted, bytes.data(), sizeof(DWORD));
    }
    if (permitted == 0) {
      return true;
    }
  }
  return false;
}

flutter::EncodableValue ClipboardService::ReadClipboard() {
  if (!OpenClipboardWithRetry()) {
    return flutter::EncodableValue();
  }

  flutter::EncodableValue value;
  std::vector<uint8_t> bytes;
  std::wstring text;
  if (IsClipboardPrivate()) {
    // Reported like an empty clipboard, so it is neither stored nor sent.
  } else if (ReadClipboardFormat(CF_UNICODETEXT, &bytes) &&
             !(text = DecodeUnicodeText(bytes)).empty()) {
    // Text wins over images: apps such as Excel or Word put a rendered picture
    // next to the text, and the text is what the user copied.
    value = flutter::EncodableValue(flutter::EncodableMap{
        {flutter::EncodableValue("type"), flutter::EncodableValue("text")},
        {flutter::EncodableValue("text"),
         flutter::EncodableValue(WideToUtf8(text))},
    });
  } else {
    const bool is_png = ReadClipboardFormat(png_format_, &bytes);
    if (is_png || ReadClipboardFormat(CF_DIB, &bytes)) {
      value = flutter::EncodableValue(flutter::EncodableMap{
          {flutter::EncodableValue("type"), flutter::EncodableValue("image")},
          {flutter::EncodableValue("format"),
           flutter::EncodableValue(is_png ? "png" : "dib")},
          {flutter::EncodableValue("bytes"),
           flutter::EncodableValue(std::move(bytes))},
      });
    }
  }

  ::CloseClipboard();
  return value;
}

bool ClipboardService::WriteText(const std::string& utf8_text) {
  std::wstring wide = Utf8ToWide(utf8_text);
  HGLOBAL handle =
      AllocGlobalBytes(wide.c_str(), (wide.size() + 1) * sizeof(wchar_t));
  if (handle == nullptr) {
    return false;
  }

  if (!OpenClipboardWithRetry()) {
    ::GlobalFree(handle);
    return false;
  }
  ::EmptyClipboard();
  bool ok = ::SetClipboardData(CF_UNICODETEXT, handle) != nullptr;
  if (!ok) {
    ::GlobalFree(handle);
  }
  ::CloseClipboard();
  return ok;
}

bool ClipboardService::WriteImage(const std::vector<uint8_t>& png_bytes,
                                  const std::vector<uint8_t>& dib_bytes) {
  if (!OpenClipboardWithRetry()) {
    return false;
  }
  ::EmptyClipboard();

  bool any = false;
  if (png_format_ != 0 && !png_bytes.empty()) {
    HGLOBAL handle = AllocGlobalBytes(png_bytes.data(), png_bytes.size());
    if (handle != nullptr) {
      if (::SetClipboardData(png_format_, handle) != nullptr) {
        any = true;
      } else {
        ::GlobalFree(handle);
      }
    }
  }
  if (!dib_bytes.empty()) {
    HGLOBAL handle = AllocGlobalBytes(dib_bytes.data(), dib_bytes.size());
    if (handle != nullptr) {
      if (::SetClipboardData(CF_DIB, handle) != nullptr) {
        any = true;
      } else {
        ::GlobalFree(handle);
      }
    }
  }

  ::CloseClipboard();
  return any;
}
