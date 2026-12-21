#include "dtmfgenerator.h"

#include <cmath>

#include "au3-command-parameters/ShuttleAutomation.h"
#include "au3-strings/TranslatableString.h"

using namespace au::effects;

// used for fadein/out needed to remove clicking noise
static const double kFadeInOut = 250.0;

const ComponentInterfaceSymbol DtmfGenerator::Symbol { TranslatableString("effects-dtmfgen", "DTMF Tones") };

DtmfGenerator::DtmfGenerator()
    : GeneratorEffect(mT0, mT1)
{
}

DtmfGenerator::~DtmfGenerator()
{
}

const EffectParameterMethods& DtmfGenerator::Parameters() const
{
    static CapturedParameters<DtmfGenerator, Sequence, DutyCycle, Amplitude>
    parameters {
        [](DtmfGenerator&, EffectSettings& es, DtmfSettings& s, bool updating) {
            if (updating) {
                if (!std::all_of(s.dtmfSequence.begin(), s.dtmfSequence.end(), [](wxUniChar c) {
                    return std::find(kSymbols.begin(), kSymbols.end(), static_cast<char>(c)) != kSymbols.end();
                })) {
                    return false;
                }
                s.Recalculate(es);
            }
            return true;
        },
    };
    return parameters;
}

// ComponentInterface implementation

ComponentInterfaceSymbol DtmfGenerator::GetSymbol() const
{
    return Symbol;
}

::TranslatableString DtmfGenerator::GetDescription() const
{
    return ::TranslatableString("effects-dtmfgen",
                                "Generates dual-tone multi-frequency (DTMF) tones like those produced by the keypad on telephones");
}

ManualPageID DtmfGenerator::ManualPage() const
{
    return L"DTMF_Tones";
}

// EffectDefinitionInterface implementation

::EffectType DtmfGenerator::GetType() const
{
    return EffectTypeGenerate;
}

bool DtmfGenerator::Instance::ProcessInitialize(
    EffectSettings& settings, double sampleRate, ChannelNames)
{
    mSampleRate = sampleRate;

    auto& dtmfSettings = GetSettings(settings);
    // EffectBase quantizes the selection after parameters are loaded.
    // Recalculate for this run, including preset-free and repeated uses.
    dtmfSettings.Recalculate(settings);
    if (!dtmfSettings.isApplyAllowed()) {
        return false;
    }

    // Match PerTrackEffect's generator length. Rounding absolute boundaries
    // avoids dropping or inventing samples when a tone or pause is very short.
    numSamplesSequence = sampleCount{ settings.extra.GetDuration() * sampleRate + 0.5 };
    numGenerated = 0;

    curSeqPos = -1; // pointer to string in dtmfSequence
    isTone = false;
    numRemaining = 0;

    return true;
}

size_t DtmfGenerator::Instance::ProcessBlock(
    EffectSettings& settings, const float* const*, float* const* outbuf,
    size_t size)
{
    auto& dtmfSettings = GetSettings(settings);
    float* buffer = outbuf[0];
    decltype(size) processed = 0;

    const auto slot = dtmfSettings.dtmfTone + dtmfSettings.dtmfSilence;
    while (size) {
        if (numRemaining == 0) {
            isTone = !isTone;
            if (isTone) {
                ++curSeqPos;
                if (static_cast<size_t>(curSeqPos) >= dtmfSettings.dtmfNTones) {
                    break;
                }
                curTonePos = 0;
            }

            const double end = curSeqPos * slot + (isTone ? dtmfSettings.dtmfTone : slot);
            const auto boundary = isTone && static_cast<size_t>(curSeqPos + 1) == dtmfSettings.dtmfNTones
                                  ? numSamplesSequence
                                  : sampleCount{ end * mSampleRate + 0.5 };
            numRemaining = boundary - numGenerated;
            if (numRemaining <= 0) {
                numRemaining = 0;
                continue;
            }
            if (isTone) {
                numSamplesTone = numRemaining;
            }
        }

        const auto len = limitSampleBufferSize(size, numRemaining);

        if (isTone) {
            // generate the tone and append
            assert(curSeqPos < static_cast<int>(dtmfSettings.dtmfNTones));
            MakeDtmfTone(
                buffer, len, mSampleRate, dtmfSettings.dtmfSequence[curSeqPos],
                curTonePos, numSamplesTone, dtmfSettings.dtmfAmplitude);
            curTonePos += len;
        } else {
            memset(buffer, 0, sizeof(float) * len);
        }

        numRemaining -= len;
        numGenerated += len;

        buffer += len;
        size -= len;
        processed += len;
    }

    return processed;
}

// EffectDtmf implementation

// Updates dtmfNTones, dtmfTone, dtmfSilence, and sometimes duration
// They depend on dtmfSequence, dtmfDutyCycle, and duration
void DtmfSettings::Recalculate(EffectSettings& settings)
{
    auto& extra = settings.extra;
    // remember that dtmfDutyCycle is in range (0.0-100.0)

    dtmfNTones = dtmfSequence.length();

    if (dtmfNTones == 0) {
        // no tones, all zero: don't do anything
        // this should take care of the case where user got an empty
        // dtmf sequence into the generator: track won't be generated
        dtmfTone = 0;
        dtmfSilence = 0;
    } else {
        if (dtmfNTones == 1) {
            // single tone, as long as the sequence
            dtmfTone = extra.GetDuration();
            dtmfSilence = 0;
        } else {
            // Don't be fooled by the fact that you divide the sequence into
            // dtmfNTones: the last slot will only contain a tone, not ending with
            // silence. Given this, the right thing to do is to divide the sequence
            // duration by dtmfNTones tones and (dtmfNTones-1) silences each sized
            // according to the duty cycle: original division was: slot=mDuration /
            // (dtmfNTones*(dtmfDutyCycle/DutyCycle.max)+(dtmfNTones-1)*(1.0-dtmfDutyCycle/DutyCycle.max))
            // which can be simplified in the one below.
            // Then just take the part that belongs to tone or silence.
            //
            double slot = extra.GetDuration()
                          / ((double)dtmfNTones + (dtmfDutyCycle / 100.0) - 1);
            dtmfTone = slot * (dtmfDutyCycle / 100.0);         // seconds
            dtmfSilence = slot * (1.0 - (dtmfDutyCycle / 100.0)); // seconds

            // Note that in the extremes we have:
            // - dutyCycle=100%, this means no silence, so each tone will measure
            // mDuration/dtmfNTones
            // - dutyCycle=0%, this means no tones, so each silence slot will
            // measure mDuration/(NTones-1) But we always count:
            // - dtmfNTones tones
            // - dtmfNTones-1 silences
        }
    }

    // `this` is the settings copy in the validator
    // Update the EffectSettings held by the dialog
    DtmfGenerator::GetSettings(settings) = *this;
}

bool DtmfSettings::isApplyAllowed() const
{
    return dtmfNTones > 0 && dtmfAmplitude >= AmplitudeMin && dtmfAmplitude <= AmplitudeMax && dtmfDutyCycle >= DutyCycleMin
           && dtmfDutyCycle <= DutyCycleMax;
}

bool DtmfGenerator::MakeDtmfTone(
    float* buffer, size_t len, float fs, char tone, sampleCount last,
    sampleCount total, float amplitude)
{
    /*
      --------------------------------------------
                  1209 Hz 1336 Hz 1477 Hz 1633 Hz

                              ABC     DEF
       697 Hz          1       2       3       A

                      GHI     JKL     MNO
       770 Hz          4       5       6       B

                      PQRS     TUV     WXYZ
       852 Hz          7       8       9       C

                              oper
       941 Hz          *       0       #       D
      --------------------------------------------
      Essentially we need to generate two sin with
      frequencies according to this table, and sum
      them up.
      sin wave is generated by:
       s(n)=sin(2*pi*n*f/fs)

      We will precalculate:
         A= 2*pi*f1/fs
         B= 2*pi*f2/fs

      And use two switch statements to select the frequency

      Note: added support for letters, like those on the keypad
            This support is only for lowercase letters: uppercase
            are still considered to be the 'military'/carrier extra
            tones.
    */

    float f1, f2 = 0.0;
    double A, B;

    // select low tone: left column
    switch (tone) {
    case '1':
    case '2':
    case '3':
    case 'A':
    case 'a':
    case 'b':
    case 'c':
    case 'd':
    case 'e':
    case 'f':
        f1 = 697;
        break;
    case '4':
    case '5':
    case '6':
    case 'B':
    case 'g':
    case 'h':
    case 'i':
    case 'j':
    case 'k':
    case 'l':
    case 'm':
    case 'n':
    case 'o':
        f1 = 770;
        break;
    case '7':
    case '8':
    case '9':
    case 'C':
    case 'p':
    case 'q':
    case 'r':
    case 's':
    case 't':
    case 'u':
    case 'v':
    case 'w':
    case 'x':
    case 'y':
    case 'z':
        f1 = 852;
        break;
    case '*':
    case '0':
    case '#':
    case 'D':
        f1 = 941;
        break;
    default:
        f1 = 0;
    }

    // select high tone: top row
    switch (tone) {
    case '1':
    case '4':
    case '7':
    case '*':
    case 'g':
    case 'h':
    case 'i':
    case 'p':
    case 'q':
    case 'r':
    case 's':
        f2 = 1209;
        break;
    case '2':
    case '5':
    case '8':
    case '0':
    case 'a':
    case 'b':
    case 'c':
    case 'j':
    case 'k':
    case 'l':
    case 't':
    case 'u':
    case 'v':
        f2 = 1336;
        break;
    case '3':
    case '6':
    case '9':
    case '#':
    case 'd':
    case 'e':
    case 'f':
    case 'm':
    case 'n':
    case 'o':
    case 'w':
    case 'x':
    case 'y':
    case 'z':
        f2 = 1477;
        break;
    case 'A':
    case 'B':
    case 'C':
    case 'D':
        f2 = 1633;
        break;
    default:
        f2 = 0;
    }

    // precalculations
    A = B = 2 * M_PI / fs;
    A *= f1;
    B *= f2;

    // now generate the wave: 'last' is used to avoid phase errors
    // when inside the inner for loop of the Process() function.
    for (decltype(len) i = 0; i < len; i++) {
        buffer[i]
            =amplitude * 0.5
              * (sin(A * (i + last).as_double()) + sin(B * (i + last).as_double()));
    }

    // generate a fade-in of duration 1/250th of second
    if (last == 0) {
        A = std::min<double>(len, (fs / kFadeInOut));
        for (size_t i = 0; i < A; i++) {
            buffer[i] *= i / A;
        }
    }

    // generate a fade-out of duration 1/250th of second
    if (last >= total - len) {
        // we are at the last buffer of 'len' size, so, offset is to
        // backup 'A' samples, from 'len'
        A = std::min<double>(len, (fs / kFadeInOut));
        wxASSERT(len >= A);
        size_t offset = len - A;
        for (size_t i = 0; i < A; i++) {
            buffer[i + offset] *= (1 - (i / A));
        }
    }
    return true;
}

std::shared_ptr<EffectInstance> DtmfGenerator::MakeInstance() const
{
    return std::make_shared<Instance>(*this);
}
