// Edit only the masked STFT coefficients. Inverse-transform the difference,
// then add it to the input. Bypassed frames therefore remain bit-identical.
#include "au3-fft/RealFFTf.h"
#include <QJsonArray>
#include <QJsonObject>
#include <algorithm>
#include <cmath>
#include <numeric>
#include <set>
#include <stdexcept>
#include <vector>

namespace {
struct Point { double t, y; };
struct Segment {
    Point a,b;
    double dt,dy;
    bool erase;
    double left() const { return std::min(a.t,b.t)-dt; }
    double right() const { return std::max(a.t,b.t)+dt; }
    double distance(double t, double y) const {
        const double x=(t-a.t)/dt, f=(y-a.y)/dy;
        const double vx=(b.t-a.t)/dt, vf=(b.y-a.y)/dy;
        const double square=vx*vx+vf*vf;
        const double u=square>1.e-15 ? std::clamp((x*vx+f*vf)/square,0.,1.) : 0.;
        return std::hypot(x-vx*u,f-vf*u);
    }
};
constexpr double pi=3.141592653589793;
}

QJsonObject spectralMask(const QJsonObject& request,float* audio,int n,int channels,int rate) {
    const auto action=request["operation"].toString();
    const bool solo=action=="solo",heal=action=="interpolate";
    if (!solo && !heal && action!="reduce") throw std::runtime_error("Choose a spectral operation.");
    const auto db=std::clamp(request["gain"].toDouble(-18),-96.,0.);
    const auto reduction=std::pow(10.,db/20)-1.;
    const auto feather=std::clamp(request["feather"].toDouble(.5),.01,1.);
    const int selected=request["channel"].toInt(-1);
    if (selected < -1 || selected >= channels) throw std::runtime_error("Choose an available channel.");
    int size=256;
    while (size<rate*.036 && size<8192) size*=2;
    const int half=size/2;
    std::vector<Segment> strokes;
    struct Span { int lo, hi; double radius; size_t offset=0; };
    std::vector<Span> spans;
    for (const auto& entry:request["strokes"].toArray()) {
        const auto stroke=entry.toObject();
        const auto dt=stroke["dt"].toDouble(),dy=stroke["dy"].toDouble();
        const bool erase=stroke["erase"].toBool();
        if (!(dt>0 && dt<=n && dy>0 && dy<=1)) throw std::runtime_error("Invalid brush radius.");
        int lo=n,hi=0;
        Point last{};
        bool start=true;
        for (const auto& pair:stroke["points"].toArray()) {
            const auto point=pair.toArray();
            if (point.size()!=2) throw std::runtime_error("Invalid brush point.");
            const Point p{point.at(0).toDouble(-1),point.at(1).toDouble(-1)};
            if (p.t<0 || p.t>n || p.y<0 || p.y>1 || strokes.size()>=30000)
                throw std::runtime_error("The mask no longer fits this audio. Select a smaller area and try again.");
            if (!erase) {
                lo=std::min(lo,std::max(0,int(std::floor(p.t-dt))));
                hi=std::max(hi,std::min(n,int(std::ceil(p.t+dt))));
            }
            strokes.push_back({start?p:last,p,dt,dy,erase});
            start=false;last=p;
        }
        if (hi>lo) spans.push_back({lo,hi,dt});
    }
    if (spans.empty()) throw std::runtime_error("Paint the sound to repair first.");

    // Overlap-add must never spill across unpainted time, even when two
    // isolated marks lie inside one FFT window. Merge only touching spans.
    std::sort(spans.begin(),spans.end(),[](auto a,auto b){return a.lo<b.lo;});
    size_t count=0;
    for (auto span:spans) {
        if (count && spans[count-1].hi>=span.lo) {
            auto& last=spans[count-1];
            last.hi=std::max(last.hi,span.hi);
            last.radius=std::min(last.radius,span.radius);
        } else spans[count++]=span;
    }
    spans.resize(count);
    size_t length=0;
    for (auto& span:spans) {
        span.offset=length;
        length+=span.hi-span.lo;
    }

    // Visit only segments that could paint this column. The index keeps
    // drawing order intact when an eraser passes over a previous stroke.
    std::vector<size_t> order(strokes.size());
    std::iota(order.begin(),order.end(),size_t{0});
    std::sort(order.begin(),order.end(),[&](size_t i,size_t j){return strokes[i].left()<strokes[j].left();});
    std::set<size_t> active;
    size_t next=0;
    auto plan=GetFFT(size);
    std::vector<float> work(size),freq(size),time(size),window(size),mask(half+1);
    std::vector<double> bins(half+1);
    std::vector<float> delta(length*channels);
    for (int i=0;i<size;++i) window[i]=float(.5-.5*std::cos(2*pi*i/size));
    for (int i=0;i<=half;++i)
        bins[i]=std::log(std::max(20.,double(i)*rate/size)/20.)/std::log(rate/40.);
    int touched=0;
    for (const auto& span:spans) {
        const int lo=span.lo,hi=span.hi;
        int hop=size/4;
        // A fine brush may fit between adjacent columns at high zoom.
        // Bound the additional work when a tiny dot overlaps a long stroke.
        const double resolution=std::max(span.radius,(hi-lo)/4096.);
        while (hop>1 && hop>resolution) hop/=2;
        // Periodic Hann windows sum to 3N/(8H) when squared. For a
        // short mark only a subset of the windows contributes.
        const float norm=8.f*hop/(3.f*size);
        std::vector<float> weights(hi-lo<size ? hi-lo : 0);
        for (int center=((lo+hop-1)/hop)*hop;center<hi;center+=hop) {
            const int base=center-half;
            const int start=std::max(0,lo-base),end=std::min(size,hi-base);
            if (!weights.empty())
                for (int j=start;j<end;++j) weights[base+j-lo]+=window[j]*window[j];
            while (next<order.size() && strokes[order[next]].left()<=center)
                active.insert(order[next++]);
            std::fill(mask.begin(),mask.end(),0.f);
            for (auto it=active.begin();it!=active.end();) {
                const auto& s=strokes[*it];
                if (center>s.right()) { it=active.erase(it); continue; }
                ++it;
                const auto low=std::min(s.a.y,s.b.y)-s.dy,high=std::max(s.a.y,s.b.y)+s.dy;
                auto k=std::lower_bound(bins.begin()+1,bins.end(),low)-bins.begin();
                for (;k<half && bins[k]<=high;++k) {
                    const auto d=s.distance(center,bins[k]);
                    if (d>=1.) continue;
                    const float value=float(.5-.5*std::cos(pi*std::min(1.,(1.-d)/feather)));
                    mask[k]=s.erase ? std::min(mask[k],1.f-value) : std::max(mask[k],value);
                }
            }
            if (*std::max_element(mask.begin(),mask.end())==0) continue;
            ++touched;
            for (int channel=0;channel<channels;++channel) {
                if (selected>=0 && channel!=selected) continue;
                const auto* source=audio+channel*n;
                for (int j=0;j<size;++j) work[j]=base+j<0 || base+j>=n?0.f:window[j]*source[base+j];
                RealFFTf(work.data(),plan.get());
                std::fill(freq.begin(),freq.end(),0.f);
                auto magnitude = [&](int k) -> double {
                    if (k<=0 || k>=half) return 0;
                    const int b=plan->BitReversed[k];
                    return std::hypot(work[b],work[b+1]);
                };
                for (int i=1;i<half;) {
                    if (mask[i]<=0.) { ++i;continue; }
                    const int left=i-1;
                    while (i<half && mask[i]>0.) ++i;
                    const int right=i;
                    const double a=magnitude(left),b=magnitude(right);
                    for (int k=left+1;k<right;++k) {
                        double factor=solo?1.:reduction;
                        if (heal) {
                            // Interpolate the local magnitude across each separate
                            // painted interval while retaining its measured phase.
                            const double m=magnitude(k),target=a+(b-a)*(k-left)/(right-left);
                            factor=m>1.e-16?std::clamp(target/m,0.,4.)-1.:0.;
                        }
                        const int ix=plan->BitReversed[k];
                        freq[2*k]=float(work[ix]*factor*mask[k]);
                        freq[2*k+1]=float(work[ix+1]*factor*mask[k]);
                    }
                }
                InverseRealFFTf(freq.data(),plan.get());
                ReorderToTime(plan.get(),freq.data(),time.data());
                for (int j=start;j<end;++j)
                    delta[channel*length+span.offset+(base+j-lo)]+=time[j]*window[j];
            }
        }
        for (int ch=0;ch<channels;++ch) {
            if (selected>=0 && ch!=selected) continue;
            for (int j=0;j<hi-lo;++j)
                delta[ch*length+span.offset+j]*=weights.empty()?norm:1.f/std::max(.25f,weights[j]);
        }
    }
    if (!touched) throw std::runtime_error("No frequency bins are painted. Enlarge the brush or zoom out.");
    if (solo) std::fill_n(audio,n*channels,0.f);
    int changed=0;
    for (const auto& span:spans) {
        const int lo=span.lo,hi=span.hi;
        const int edge=std::max(1,std::min(rate/300,(hi-lo)/3));
        for (int ch=0;ch<channels;++ch) {
            if (selected>=0 && ch!=selected) continue;
            for (int i=lo;i<hi;++i) {
                const auto fade=.5-.5*std::cos(pi*std::min({edge,i-lo,hi-1-i})/edge);
                auto& sample=audio[ch*n+i];
                const float value=sample+float(fade*delta[ch*length+span.offset+(i-lo)]);
                if (sample!=value) { sample=value; ++changed; }
            }
        }
    }
    return {{"changed",changed},{"first",spans.front().lo},{"end",spans.back().hi}};
}
