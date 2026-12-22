import test from 'node:test';
import assert from 'node:assert/strict';
import {categoryFor, extractAudio, groupTools, rankTools, suggestNext, validateArgs} from '../ui/providers.js';
import {recommended,voices} from '../ui/guided.js';

const sunoCreate = {name: 'suno_create_song', title: 'Create song', description: 'Suno song creation from a prompt', inputSchema: {type: 'object', properties: {}, required: []}};
const speech = {name: 'elevenlabs_tts', title: 'Speak text', description: 'ElevenLabs speech synthesis', inputSchema: {type: 'object', properties: {}, required: []}};
const account = {name: 'credits_balance', title: 'Balance', description: 'Check account credits quota', inputSchema: {type: 'object', properties: {}, required: []}};

test('module imports without a DOM and ranks music-first', () => {
  assert.equal(typeof document, 'undefined');
  const ranked = rankTools([account, speech, sunoCreate]);
  assert.deepEqual(ranked.map((t) => t.name), ['suno_create_song', 'elevenlabs_tts', 'credits_balance']);
  assert.equal(categoryFor(sunoCreate), 'Song creation');
  assert.equal(categoryFor(speech), 'Speech & voice');
  assert.equal(categoryFor(account), 'Account & billing');
  assert.deepEqual(groupTools([account, speech, sunoCreate]).map((g) => g.title), ['Song creation', 'Speech & voice', 'Account & billing']);
});

test('validateArgs enforces required, types, enums and numeric ranges', () => {
  const tool = {name: 't', inputSchema: {type: 'object', additionalProperties: false,
    properties: {
      prompt: {type: 'string', minLength: 1},
      steps: {type: 'integer', minimum: 1, maximum: 50},
      ratio: {type: 'number', minimum: 0, maximum: 1},
      voice: {type: 'string', enum: ['a', 'b']},
      fixed: {type: 'boolean'},
      tags: {type: 'array', maxItems: 2},
    }, required: ['prompt']}};
  assert.deepEqual(validateArgs(tool, {prompt: 'hi', steps: 4, voice: 'a', fixed: true}), {prompt: 'hi', steps: 4, voice: 'a', fixed: true});
  for (const args of [{}, {prompt: 'x', steps: 0}, {prompt: 'x', steps: 1.5}, {prompt: 'x', voice: 'z'},
      {prompt: 'x', fixed: 'yes'}, {prompt: 'x', ratio: 9}, {prompt: 'x', tags: ['a', 'b', 'c']},
      {prompt: 'x', extra: 1}, {prompt: 7}, 'nope']) {
    assert.throws(() => validateArgs(tool, args), /Missing|Invalid|Expected/);
  }
});

test('extractAudio finds nested Suno stems, text links and dedupes', () => {
  const result = {content: [{type: 'text', text: 'Mix ready https://cdn.example/song.mp3 and notes https://example.com/page'}],
    structuredContent: {songs: [{title: 'Neon', audio_url: 'https://cdn.example/song.mp3',
      stems: [{name: 'vocals', url: 'https://cdn.example/vocals.wav'}, {name: 'drums', url: 'https://cdn.example/drums.wav'}]}]}};
  const found = extractAudio(result);
  assert.deepEqual(found.map((a) => a.url), ['https://cdn.example/song.mp3', 'https://cdn.example/vocals.wav', 'https://cdn.example/drums.wav']);
  assert.equal(found[1].name, 'vocals');
  assert.deepEqual(extractAudio({content: [{type: 'text', text: 'see https://example.com/page'}]}), []);
  assert.deepEqual(extractAudio(null), []);
});

test('suggestNext surfaces a follow-up tool for a discovered song id', () => {
  const followup = {name: 'suno_extend', title: 'Extend', description: 'Suno song extend from songId',
    inputSchema: {type: 'object', properties: {songId: {type: 'string'}}, required: []}};
  const next = suggestNext([followup, account], {content: [], structuredContent: {songId: 'abc-123'}});
  assert.equal(next.idValue, 'abc-123');
  assert.deepEqual(next.tools.map((t) => t.name), ['suno_extend']);
  assert.equal(suggestNext([account], {content: [], structuredContent: {}}), null);
});

test('ElevenLabs defaults to speech and uses only the workspace voice and matching model',()=>{
  const speech={name:'creative_generate_speech'};
  assert.equal(rankTools([account,{name:'creative_generate_in_flow'},speech])[0],speech);
  const result={content:[{text:JSON.stringify({voices:[{name:'Demo',voice_id:'v123'},{}]})}]};
  assert.deepEqual(voices(result),[{label:'Demo',id:'v123'}]);
  const models={structuredContent:{node_types:[{type:'tts',default_model_id:'speech-1'},{type:'music',default_model_id:'music-1'}]}};
  assert.equal(recommended(models,'tts'),'speech-1');
  assert.equal(recommended(models,'sfx'),undefined);
});
