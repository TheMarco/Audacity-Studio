import test from 'node:test';
import assert from 'node:assert/strict';
import {categoryFor, extractAudio, extractTexts, groupTools, handoffFields, inferHandoffArgs, rankTools, suggestHandoffTargets, suggestNext, validateArgs} from '../ui/providers.js';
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

test('embedded audio wins over a link and only ElevenLabs collapses identical takes', () => {
  const result={content:[
    {type:'resource',resource:{name:'Voice',uri:'https://example.org/original.wav',mimeType:'audio/WAV; codecs=1',blob:'AAAA'}},
    {type:'audio',title:'Alternate',mimeType:'audio/wav',data:'AAAA'},
    {type:'resource_link',name:'Room',uri:'https://example.org/result/4',mimeType:'audio/flac'},
    {type:'resource_link',name:'Picture',uri:'https://example.org/image',mimeType:'image/jpeg'},
  ]};
  assert.deepEqual(extractAudio(result),[
    {name:'Voice',url:'data:audio/wav;base64,AAAA'},
    {name:'Alternate',url:'data:audio/wav;base64,AAAA'},
    {name:'Room',url:'https://example.org/result/4'},
  ]);
  assert.deepEqual(extractAudio(result,'elevenlabs').map(item=>item.name),['Voice','Room']);
});

test('suggestNext surfaces a follow-up tool for a discovered song id', () => {
  const followup = {name: 'suno_extend', title: 'Extend', description: 'Suno song extend from songId',
    inputSchema: {type: 'object', properties: {songId: {type: 'string'}}, required: []}};
  const next = suggestNext([followup, account], {content: [], structuredContent: {songId: 'abc-123'}});
  assert.equal(next.idValue, 'abc-123');
  assert.deepEqual(next.tools.map((t) => t.name), ['suno_extend']);
  assert.equal(suggestNext([account], {content: [], structuredContent: {}}), null);
});

test('handoff extracts texts and matches compatible fields without calling', () => {
  const result = {content: [{type: 'text', text: 'A misty folk verse about harbors'}],
    structuredContent: {transcript: 'A misty folk verse about harbors', audio_url: 'https://cdn.example/take.wav'}};
  assert.deepEqual(extractTexts(result), ['A misty folk verse about harbors']);
  assert.deepEqual(extractTexts(null), []);
  const tts = {name: 'speak', title: 'Speak', description: 'speech',
    inputSchema: {type: 'object', properties: {text: {type: 'string'}, voice: {type: 'string', enum: ['a']}}, required: []}};
  const remix = {name: 'remix', title: 'Remix', description: 'remix audio',
    inputSchema: {type: 'object', properties: {audio_url: {type: 'string'}, prompt: {type: 'string'}}, required: []}};
  const billing = {name: 'balance', title: 'Balance', description: 'credits',
    inputSchema: {type: 'object', properties: {verbose: {type: 'boolean'}}, required: []}};
  assert.deepEqual(handoffFields(tts), {textFields: ['text'], urlFields: []});
  assert.deepEqual(handoffFields(remix), {textFields: ['prompt'], urlFields: ['audio_url']});
  assert.deepEqual(handoffFields(billing), {textFields: [], urlFields: []});
  const serversTools = [{id: 'a', tools: [tts]}, {id: 'b', tools: [remix, billing]}];
  const targets = suggestHandoffTargets(serversTools, 'a', result);
  assert.deepEqual(targets.map((t) => t.tool.name), ['remix']);
  assert.equal(targets[0].serverId, 'b');
  const args = inferHandoffArgs(remix, {texts: extractTexts(result), audios: extractAudio(result)});
  assert.deepEqual(args, {prompt: 'A misty folk verse about harbors', audio_url: 'https://cdn.example/take.wav'});
  assert.deepEqual(validateArgs(remix, args), args);
  assert.deepEqual(suggestHandoffTargets(serversTools, 'a', {content: [], structuredContent: {}}), []);
  assert.deepEqual(suggestHandoffTargets([{id: 'a', tools: [tts]}], 'a', result), []);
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

test('handoff leaves voice IDs alone and preserves array argument types',()=>{
  const tool={inputSchema:{type:'object',properties:{
    voice_id:{type:'string'},model_id:{type:'string'},audio_urls:{type:'array',items:{type:'string'}}
  }}};
  const url='https://cdn.example/take.wav';
  assert.deepEqual(inferHandoffArgs(tool,{audios:[url],texts:['hello']}),{audio_urls:[url]});
});

import {catalog,readItem} from '../ui/library.js';
test('prompt arguments, resource expansion and audio content are kept distinct from tools',async()=>{
  const [prompt,resource,template]=catalog({prompts:[{name:'write',arguments:[{name:'line',required:true}]}],
    resources:[{uri:'audio://studio/sample'}],resourceTemplates:[{uriTemplate:'file://stems/{take}{?format,voice}'}]});
  assert.equal(categoryFor(prompt),'Prompts');
  assert.throws(()=>validateArgs(prompt,{}));
  const content=await readItem(prompt,{line:'one'},async(method,args)=>{
    assert.equal(method,'prompts/get');
    assert.deepEqual(args,{name:'write',arguments:{line:'one'}});
    return {messages:[{content:{type:'text',text:'A mix'}}]};
  });
  assert.deepEqual(extractTexts(content),['A mix']);
  assert.equal(categoryFor(resource),'Resources');
  const result=await readItem(template,{take:'A / B',format:'wav'},async(method,args)=>{
    assert.equal(method,'resources/read');
    assert.equal(args.uri,'file://stems/A%20%2F%20B?format=wav');
    return {contents:[{mimeType:'audio/wav',blob:'AAAA'}]};
  });
  assert.equal(extractAudio(result)[0].url,'data:audio/wav;base64,AAAA');
});

import {catalogRows} from '../ui/guided.js';
test('Scenario picker shows distinct choices with the original service IDs',()=>{
  const reply={content:[{text:JSON.stringify({teams:[{id:'a',name:'Artists'},{id:'a'},{}]})}]};
  assert.deepEqual(catalogRows(reply,'teams'),[['a','Artists']]);
  assert.deepEqual(catalogRows({structuredContent:{models:[{endpoint_id:'provider/audio',display_name:'Audio'}]}},'models'),[['provider/audio','Audio']]);
  assert.throws(()=>catalogRows({isError:true,content:[{text:'Unavailable'}]},'projects'));
});
