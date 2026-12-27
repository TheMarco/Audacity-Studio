// Provider libraries reuse the same schema forms, recent results and audition
// controls as tools. Keep their dispatch separate from tool names and arguments.
const item=Symbol('library');
const variables=/{([?&+]?)([\w.-]+(?:,[\w.-]+)*)}/g;
export function catalog(reply){
  if(Array.isArray(reply))return reply;
  const entries=[...(reply.tools??[])];
  function add(group,label,spec,fields){
    const schema={type:'object',properties:Object.fromEntries(fields.map(f=>[f.name,{type:'string',description:f.description}])),
      required:fields.filter(f=>f.required).map(f=>f.name)};
    entries.push({name:'studio:'+group+':'+entries.length,title:spec.title||spec.name||label,
      description:spec.description,inputSchema:schema,[item]:{group,spec}});
  }
  for(const p of reply.prompts??[])if(p?.name)add('Prompts',p.name,p,p.arguments??[]);
  for(const r of reply.resources??[])if(r?.uri)add('Resources',r.uri,r,[]);
  for(const t of reply.resourceTemplates??[]){
    if(!t?.uriTemplate)continue;
    const fields=[];
    for(const [,op,names] of t.uriTemplate.matchAll(variables)){
      for(const name of names.split(','))fields.push({name,required:op!=='?'&&op!=='&'});
    }
    add('Resource templates',t.uriTemplate,t,fields);
  }
  return entries;
}
export const groupFor=t=>t[item]?.group;
export async function readItem(entry,args,request){
  const {group,spec}=entry[item];
  let contents;
  if(group==='Prompts'){
    const reply=await request('prompts/get',{name:spec.name,arguments:args});
    contents=(reply.messages??[]).map(m=>m.content);
  }else{
    let uri=spec.uri;
    if(!uri){
      uri=spec.uriTemplate.replace(variables,(_match,op,names)=>{
        const query=op==='?'||op==='&';
        const values=names.split(',').flatMap(key=>{
          const raw=args[key];
          if(!raw&&query)return [];
          if(!raw)throw Error('Fill in '+key+' to open this resource.');
          const value=op==='+'?encodeURI(raw):encodeURIComponent(raw);
          return [query?encodeURIComponent(key)+'='+value:value];
        });
        return query&&values.length?op+values.join('&'):values.join(',');
      });
      if(/[{}]/.test(uri))throw Error('This resource needs a more complex URI template.');
    }
    contents=(await request('resources/read',{uri})).contents??[];
  }
  const content=contents.flatMap(c=>{
    const value=c?.resource??c;
    if(typeof value?.text==='string')return [{type:'text',text:value.text}];
    const name=value?.name||value?.title||spec.title||spec.name;
    if(/^audio\//i.test(value?.mimeType)&&(value.blob||value.data))
      return [{type:'audio',name,mimeType:value.mimeType,data:value.blob||value.data}];
    if(value?.uri?.startsWith('https://'))return [{url:value.uri,name,mimeType:value.mimeType}];
    return [];
  });
  if(!content.length)throw Error('This item contains no supported text or audio.');
  return {content};
}
