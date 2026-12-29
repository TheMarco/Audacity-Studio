// The Mac editor and Desktop worker share the same detectors and audition DSP.
// All positions here are half-open sample ranges relative to one buffer.
#include "engine_internal.h"
#include "au3-fft/RealFFTf.h"
#include <QJsonDocument>
#include <QJsonObject>
#include <QJsonArray>
#include <algorithm>
#include <array>
#include <cmath>
#include <numeric>
#include <stdexcept>

QJsonObject spectralMask(const QJsonObject&,float*,int,int,int);

namespace {
using namespace au_studio;

struct Finding { int start, end, channel; QString kind; double score; };
using List = std::vector<Finding>;
void add(List& list, int a, int b, int channel, QString kind, double score) {
    if (b > a && list.size() < 30000)
        list.push_back({a,b,channel,std::move(kind),std::clamp(score,0.,1.)});
}

// Frequency fingerprints retain the relative level of each part of the
// event, but are invariant to the gain of a copy of the entire sound.
struct Spectrum {
    std::array<float,16> bins {};
    double rms = 0, high = 0, low = 0, concentration = 0;
};
class Analyzer {
    int rate, size = 128;
    HFFT plan;
    std::vector<float> window, work;
    std::vector<int> band;
public:
    const int hop;
    Analyzer(int sr) : rate(sr), hop(sr / 200) {
        while (size < 4*hop) size *= 2;
        plan = GetFFT(size);
        window.resize(4 * hop);
        work.resize(size);
        band.resize(size/2);
        for (size_t i=0;i<window.size();++i)
            window[i] = float(.5 - .5 * std::cos(6.283185307179586*i/window.size()));
        for (int i=1;i<size/2;++i)
            band[i] = std::clamp(int(std::log2(double(i)*rate/size/60.)*2),0,15);
    }
    std::vector<Spectrum> analyze(const float* x, int n) {
        std::vector<Spectrum> result;
        result.reserve(n/hop+1);
        for (int start=0; start<n; start+=hop) {
            Spectrum s;
            std::fill(work.begin(),work.end(),0.f);
            const auto count = std::min(hop,n-start);
            for (int j=0;j<count;++j) s.rms += double(x[start+j])*x[start+j];
            s.rms = std::sqrt(s.rms/count);
            if (s.rms < .00001) { result.push_back(s); continue; }
            for (int j=0;j<4*hop;++j) {
                const auto at=start+j-2*hop;
                if (at>=0 && at<n) work[j]=x[at]*window[j];
            }
            RealFFTf(work.data(),plan.get());
            double total=1.e-24;
            for (int i=1;i<size/2;++i) {
                const auto k=plan->BitReversed[i];
                const auto v=double(work[k])*work[k]+double(work[k+1])*work[k+1];
                total+=v;
                s.concentration=std::max(s.concentration,v);
                const auto hz=double(i)*rate/size;
                if (hz<175) s.low+=v;
                if (hz>3650) s.high+=v;
                s.bins[band[i]]+=float(v);
            }
            s.low/=total; s.high/=total; s.concentration/=total;
            for (auto& v:s.bins) v=float(std::sqrt(v/total*s.rms));
            result.push_back(s);
        }
        return result;
    }
};

void similar(List& list, int ch, const std::vector<Spectrum>& search, const std::vector<Spectrum>& query,
             int hop, int frames, int length, double sensitivity) {
    if (query.empty() || length>frames) return;
    std::vector<double> energy(search.size()+1);
    for (size_t i=0;i<search.size();++i) energy[i+1]=energy[i]+search[i].rms;
    const auto target = std::accumulate(query.begin(),query.end(),0.,[](double n,auto& f){return n+f.rms;});
    if (target < query.size()*.00005) throw std::runtime_error("Select a noise with an audible signal.");
    std::vector<std::pair<double,int>> scores;
    const size_t stride=std::max<size_t>(1,query.size()/90);
    double queryPower=0;
    for (size_t j=0;j<query.size();j+=stride) queryPower+=query[j].rms;
    for (size_t i=0;i+query.size()<=search.size() && i*hop+length<=static_cast<size_t>(frames);++i) {
        if (energy[i+query.size()]-energy[i]<query.size()*.00005) continue;
        double dot=0,power=0;
        for (size_t j=0;j<query.size();j+=stride) {
            const auto& q=query[j];
            const auto& s=search[i+j];
            power+=s.rms;
            dot+=std::inner_product(s.bins.begin(),s.bins.end(),q.bins.begin(),0.);
        }
        const double score = dot / std::sqrt(std::max(1.e-24,queryPower*power));
        if (score>=.956-.21*sensitivity) scores.emplace_back(score,int(i)*hop);
    }
    std::sort(scores.begin(),scores.end(),std::greater<>());
    std::vector<int> found;
    for (const auto& [score,at]:scores) {
        if (std::any_of(found.begin(),found.end(),[&](int i){return std::abs(at-i)<length;})) continue;
        found.push_back(at);
        add(list,at,at+length,ch,"match",score);
        if (found.size()>=500) break;
    }
}

void transients(List& list, const float* x, int n, int ch, int rate, double sensitivity) {
    const int window=std::max(4,rate/1200), surroundings=rate/250;
    int previous=-window;
    for (int i=0;i<n;) {
        if (std::abs(x[i])>=.999f) {
            const int first=i++;
            while (i<n && std::abs(x[i])>=.999f && std::signbit(x[first])==std::signbit(x[i])) ++i;
            if (i-first>=3) {
                if (!list.empty() && list.back().kind=="clip" && list.back().channel==ch &&
                    first-list.back().end < rate/100 && i-list.back().start<2*rate) list.back().end=i;
                else add(list,first,i,ch,"clip",.99);
                previous=i;
                continue;
            }
            i=first;
        }
        if (i>0 && i+1<n && i>previous && std::abs(x[i]-x[i-1])>.22-.18*sensitivity) {
            int j=i+1;
            while (j<n && j<i+window && std::abs(x[j]-x[i-1])>.25*std::abs(x[i]-x[i-1])) ++j;
            if (j<n && j<i+window) {
                double peak=0,power=0; int samples=0;
                for (int k=std::max(0,i-surroundings);k<std::min(n,j+surroundings);++k) {
                    if (k>=i && k<j) { peak=std::max(peak,double(std::abs(x[k]))); continue; }
                    power+=x[k]*x[k];++samples;
                }
                const auto ratio=peak/std::max(.003,std::sqrt(power/std::max(1,samples)));
                if (ratio>10.-7*sensitivity && (j-i<3 || peak<.999)) {
                    add(list,i,j,ch,"click",.50+.04*ratio);
                    previous=j+window;
                }
            }
        }
        ++i;
    }
}

void voiceEvents(List& list, const std::vector<Spectrum>& windows, int n, int ch, int hop, double sensitivity) {
    const int count=int(windows.size());
    auto runs = [&](const char* kind,int minimum,int maximum, auto score) {
        for (int i=0;i<count;) {
            if (!score(windows[i])) { ++i; continue; }
            int a=i,b=i;
            double confidence=0; int hits=0;
            while (i<count && i-b<=2) {
                if (const double value=score(windows[i])) { confidence+=value; ++hits; b=i; }
                ++i;
            }
            if (hits<minimum || b+1-a>maximum) continue;
            add(list,std::max(0,(a-1)*hop),std::min(n,(b+2)*hop),ch,kind,confidence/hits);
        }
    };
    const double floor=.005*std::pow(.04,sensitivity);
    runs("ess",4,100,[&](const Spectrum& s) {
        return s.rms>floor*3 && (s.rms>=.018+.035*sensitivity || s.high>=.63) &&
               s.high>.65-.4*sensitivity && s.concentration<.28 ? .5+s.high*.49 : 0.;
    });
    runs("pop",3,50,[&](const Spectrum& s) {
        return s.rms>std::max(.012,floor*16) && s.low>.95-.27*sensitivity ? .35+.58*s.low : 0.;
    });
    runs("breath",15,300,[&](const Spectrum& s) {
        return s.rms>floor && s.rms<.018+.035*sensitivity && s.low<.25 && s.high<.63 &&
               s.concentration<.065+.1*sensitivity ? .87-s.concentration : 0.;
    });
    for (int i=2;i+2<count;++i) {
        const auto& s=windows[i];
        if (s.rms<floor*4 || s.low>.28 || s.high<.06 || s.rms<windows[i-1].rms || s.rms<=windows[i+1].rms) continue;
        const double ratio=s.rms/std::max(floor,(windows[i-2].rms+windows[i+2].rms)*.5);
        if (ratio>8-5*sensitivity) add(list,(i-1)*hop,std::min(n,(i+2)*hop),ch,"mouth",.45+.05*ratio);
    }
}

QJsonObject scan(float* audio, int frames, int channels, int rate, const float* example, int length, double sensitivity) {
    Analyzer analyzer(rate);
    auto pattern=analyzer.analyze(example,length);
    List events;
    for (int ch=0;ch<channels;++ch) {
        auto* samples=audio+ch*frames;
        const auto windows=analyzer.analyze(samples,frames);
        if (length) similar(events,ch,windows,pattern,analyzer.hop,frames,length,sensitivity);
        else {
            transients(events,samples,frames,ch,rate,sensitivity);
            voiceEvents(events,windows,frames,ch,analyzer.hop,sensitivity);
        }
    }
    // A short isolated click is also a high-frequency transient. Keep its
    // precise range instead of offering a second, wider mouth-click edit.
    std::stable_sort(events.begin(),events.end(),[](const auto& a,const auto& b){
        return a.start<b.start;
    });
    QJsonArray rows;
    bool truncated=false;
    for (const auto& hit:events) {
        if (hit.kind=="mouth") {
            auto it=std::lower_bound(events.begin(),events.end(),hit.start-rate/20,
                                     [](const auto& a,int b){ return a.start<b; });
            for (;it!=events.end() && it->start<hit.end;++it)
                if (it->channel==hit.channel && (it->kind=="click" || it->kind=="clip") && it->end>hit.start) break;
            if (it!=events.end() && it->start<hit.end) continue;
        }
        if (rows.size()>=4000) { truncated=true;break; }
        rows.append(QJsonObject{{"first",hit.start},{"end",hit.end},{"channel",hit.channel},
                                {"kind",hit.kind},{"confidence",hit.score}});
    }
    return {{"events",rows},{"truncated",truncated}};
}


void interpolate(float* data, int frames, int a, int b, double strength, bool peak) {
    if (a==0 || b>=frames) throw std::runtime_error("This event needs intact samples on both sides. Skip it or choose a longer source.");
    const double left=data[a-1],right=data[b],width=b-a+1;
    const double limit=peak?.9:std::abs(left-right)+.08;
    auto slope = [=](double v){return std::clamp(v*width,-limit,limit);};
    const double in=a>1?slope(left-data[a-2]):0, out=b+1<frames?slope(data[b+1]-right):0;
    for (int j=a;j<b;++j) {
        const double f=(j-a+1)/width, g=1-f;
        const double result=g*g*((1+2*f)*left+f*in)+f*f*((1+2*g)*right-g*out);
        data[j]+=float(strength*(result-data[j]));
    }
}

void repair(float* data, int frames, int rate, int a, int b, const QString& kind, double strength) {
    if (kind=="click") {
        interpolate(data,frames,a,b,strength,false);
    } else if (kind=="clip") {
        for (int i=a;i<b;) {
            if (std::abs(data[i])<.999f) { ++i; continue; }
            const int first=i++;
            while (i<b && std::abs(data[i])>=.999f && std::signbit(data[first])==std::signbit(data[i])) ++i;
            if (i-first>=3) interpolate(data,frames,first,i,strength,true);
        }
    } else {
        if (kind!="ess" && kind!="pop" && kind!="breath" && kind!="mouth" && kind!="match")
            throw std::runtime_error("Unknown repair.");
        const double k=1-std::exp(-6.283185307179586*(kind=="ess"?3550:185)/rate);
        const int edge=std::max(1,std::min((b-a)/3,rate/(kind=="mouth"?1000:180)));
        double low=0;
        for (int i=std::max(0,a-rate/50);i<b;++i) {
            low+=k*(data[i]-low);
            if (i<a) continue;
            const double fade=.5-.5*std::cos(3.141592653589793*std::min({edge,i-a,b-1-i})/edge);
            const double remove=kind=="ess"?data[i]-low:kind=="pop"?low:data[i];
            data[i]-=float((1-std::pow(10.,-1.35*strength))*fade*remove);
        }
    }
}

// Compare a neighborhood on either side of each candidate and its
// destination. Time compression is never involved. Fractional-beat shifts
// are explicitly flagged for review even if the spectral match is strong.
QJsonObject fitJoins(const float* mono,int n,int rate,const QJsonObject& q) {
    const auto bpm=q["bpm"].toDouble(),target=q["target"].toDouble();
    const auto intro=q["intro"].toDouble(-1),outro=q["outro"].toDouble(-1);
    if (bpm<20 || bpm>400 || target<=0 || target>86400 || intro<0 || outro<0)
        throw std::runtime_error("Check the tempo, duration and protected sections.");
    const double beat=60/bpm,source=q["duration"].toDouble(double(n)/rate);
    if (std::abs(source-double(n)/rate)>.01) throw std::runtime_error("The source duration changed.");
    const double skip=source-target;
    const double first=intro+std::max(0.,-skip)+.011, last=std::min(target,source)-outro-.011;
    if (first>last || std::abs(skip)<.00001)
        throw std::runtime_error("Choose a different length or protect a shorter intro and ending.");
    Analyzer analyzer(rate);
    const auto features=analyzer.analyze(mono,n);
    const auto fps=double(rate)/analyzer.hop;
    const int radius=int(std::min(.5,beat)*fps);
    const bool inTime=std::abs(skip-std::round(skip/beat)*beat)<.004;
    std::vector<std::pair<double,double>> candidates;
    for (double t=std::ceil(first/beat)*beat;t<=last;t+=beat) {
        const int a=int(std::round(t*fps)),b=int(std::round((t+skip)*fps));
        double dot=0,p=0,v=0;
        for (int j=-radius;j<radius;++j) {
            if (a+j<0 || b+j<0 || std::max(a,b)+j>=static_cast<int>(features.size())) continue;
            const auto& x=features[a+j];
            const auto& y=features[b+j];
            dot+=std::inner_product(x.bins.begin(),x.bins.end(),y.bins.begin(),0.);
            p+=x.rms;v+=y.rms;
        }
        const double score=std::min(1.,2*dot/std::max(.00001,p+v));
        candidates.emplace_back(score,t);
    }
    std::sort(candidates.begin(),candidates.end(),std::greater<>());
    QJsonArray joins;
    std::vector<double> times;
    for (const auto& [score,t]:candidates) {
        if (std::any_of(times.begin(),times.end(),[&](double other){return std::abs(t-other)<1.95*beat;})) continue;
        times.push_back(t);
        joins.append(QJsonObject{{"seam",t},{"score",score}});
        if (times.size()==5) break;
    }
    return {{"joins",joins},{"inTime",inTime}};
}

QJsonObject runReview(const QJsonObject& request,float* audio,int samples) {
    const int n=request["frames"].toInt(),rate=request["rate"].toInt(),ch=request["channels"].toInt();
    const int example=request["exampleFrames"].toInt(0);
    if (!audio || n<1 || n>64000000 || rate<8000 || rate>192000 || (ch!=1 && ch!=2) ||
        example<0 || example>rate*3 || (example>0 && example<rate/50) || samples!=n*ch+example ||
        !std::all_of(audio,audio+samples,[](float x){return std::isfinite(x);}))
        throw std::runtime_error("Check the audio format and select between 20 ms and 3 s for an example.");
    const auto action=request["action"].toString();
    if (action=="fit") return fitJoins(audio,n,rate,request);
    if (action=="spectral") return spectralMask(request,audio,n,ch,rate);
    if (action=="scan")
        return scan(audio,n,ch,rate,audio+n*ch,example,std::clamp(request["sensitivity"].toDouble(.5),0.,1.));
    if (action!="repair") throw std::runtime_error("Choose a review action.");
    const auto edits=request["edits"].toArray();
    if (edits.empty() || edits.size()>5000) throw std::runtime_error("Select between 1 and 5,000 events.");
    const auto strength=request["strength"].toDouble(.75);
    if (strength<0 || strength>1) throw std::runtime_error("Choose a repair strength between 0 and 100%.");
    // A broad finding (e.g. breath) can overlap an explicitly ignored
    // consonant or click. Protect that sound on its own channel, including
    // when it is hidden by the current filter. Fade the correction back in
    // over 2 ms rather than creating new discontinuities at the edges.
    std::array<std::vector<std::pair<int,int>>,2> keep;
    for (const auto& entry : request["preserve"].toArray()) {
        const auto v = entry.toObject();
        const int channel = v["channel"].toInt(-1), a = v["first"].toInt(-1), b = v["end"].toInt(-1);
        if (channel < 0 || channel >= ch || a < 0 || b <= a || b > n)
            throw std::runtime_error("An ignored sound has moved. Scan again.");
        keep[channel].emplace_back(a,b);
    }
    const auto feather = std::max(1, rate/500);
    int changed=0;
    for (const auto& row:edits) {
        const auto edit=row.toObject();
        const auto channel=edit["channel"].toInt(-1),a=edit["first"].toInt(-1),b=edit["end"].toInt(-1);
        if (a<0 || b<=a || b>n || channel<0 || channel>=ch)
            throw std::runtime_error("A finding no longer fits the selected clip. Scan again.");
        auto* plane=audio+channel*n;
        std::vector<float> before(plane+a,plane+b);
        repair(plane,n,rate,a,b,edit["kind"].toString(),strength);
        for (const auto& [first,end] : keep[channel]) {
            if (first >= b+feather || end+feather <= a) continue;
            for (int i=std::max(a,first-feather); i<std::min(b,end+feather); ++i) {
                const auto distance = std::max(first-i,i-end+1);
                const auto original = before[i-a];
                if (distance <= 0) plane[i] = original;
                else {
                    const float mix = .5f-.5f*float(std::cos(3.141592653589793*distance/feather));
                    plane[i] = original + (plane[i]-original)*mix;
                }
            }
        }
        if (!std::equal(before.begin(),before.end(),plane+a)) ++changed;
    }
    return {{"changed",changed}};
}
}

char* au_audio_review(const char* json, float* audio, int samples) {
    QJsonObject result;
    try {
        if (!json) return nullptr;
        result=runReview(QJsonDocument::fromJson(json).object(),audio,samples);
    } catch (const std::exception& e) {
        result={{"error",QString::fromUtf8(e.what())}};
    } catch (...) {
        result={{"error","Could not process this audio."}};
    }
    return au_studio::dupCString(QJsonDocument(result).toJson(QJsonDocument::Compact).toStdString());
}
