#pragma once
#include <QString>
#include <string>

namespace muse {

struct String : public std::u16string {
    using std::u16string::u16string;
    static String fromUtf8(const char* s) {
        if (!s) return {};
        QString qs = QString::fromUtf8(s);
        return String(reinterpret_cast<const char16_t*>(qs.utf16()), qs.size());
    }
    static String fromStdString(const std::string& s) {
        return fromUtf8(s.c_str());
    }
    QString toQString() const {
        return QString::fromUtf16(reinterpret_cast<const char16_t*>(c_str()), static_cast<qsizetype>(size()));
    }
    std::string toStdString() const {
        return toQString().toUtf8().toStdString();
    }
    String arg(const String& a) const {
        return fromQString(toQString().arg(a.toQString()));
    }
    template<typename T>
    String arg(const T& v) const {
        return fromQString(toQString().arg(v));
    }
    static String fromQString(const QString& qs) {
        return String(reinterpret_cast<const char16_t*>(qs.utf16()), qs.size());
    }
};

struct TranslatableString {
    const char* context = nullptr;
    String str;
    const char* disambiguation = nullptr;
    int defaultN = -1;

    TranslatableString() = default;
    TranslatableString(const char* ctx, const char* s, const char* dis = nullptr, int n = -1)
        : context(ctx), str(String::fromUtf8(s)), disambiguation(dis), defaultN(n) {}
    TranslatableString(const char* ctx, const String& s, const char* dis = nullptr, int n = -1)
        : context(ctx), str(s), disambiguation(dis), defaultN(n) {}

    static TranslatableString untranslatable(const char* s) { return TranslatableString(nullptr, s); }
    static TranslatableString untranslatable(const String& s) { return TranslatableString(nullptr, s); }

    bool isEmpty() const { return str.empty(); }
    String translated() const { return str; }
    QString qTranslated() const { return str.toQString(); }
    std::string toStdString() const { return str.toStdString(); }
};

inline String mtrc(const char*, const char* key) {
    return String::fromUtf8(key);
}

} // namespace muse
