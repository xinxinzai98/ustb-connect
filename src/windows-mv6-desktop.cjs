'use strict';
const {call}=require('./control.cjs');

// Windows has one SYSTEM worker; the desktop only presents its authenticated responses.
class WindowsMv6Desktop {
  constructor({serviceCall=call}={}){this.call=serviceCall;this.value=null;}
  observed(value,connected){this.value=connected&&value?.mv6?value.mv6:null;}
  disconnected(){this.value=null;}
  snapshot(){return this.value?{...this.value}:{supported:true,installed:false,configured:false,enabled:false,fresh:false,status:'Unavailable',statusLabel:'请安装并连接新版系统后台',platform:'win32'};}
  async command(action){
    const methods={probe:'mv6Probe',pause:'mv6Pause',resume:'mv6Resume'};
    if(!methods[action])throw new Error('操作不支持');
    this.value=await this.call(methods[action],{},undefined,{timeout:action==='probe'?120000:60000});
    return {ok:true,snapshot:this.snapshot(),message:action==='probe'?'只读检测完成，未提交校园认证。':action==='pause'?'IPv6 自动维护已暂停。':'IPv6 自动维护已启用，仍保留关联保护与冷却限制。'};
  }
  addressOptions(body={}){return this.call('mv6Options',body);}
  async enroll(body){this.value=await this.call('mv6Enroll',body);return {message:'已记录本机网卡与当前校园会话，尚未启用维护。'};}
  async associateOnce(body){this.value=await this.call('mv6AssociateOnce',body,undefined,{timeout:180000});return {message:this.value.statusLabel};}
  async prepareAddressChange(mode,address){this.value=await this.call('mv6Fixed',{confirm:true,mode,address},undefined,{timeout:120000});return {message:'地址模式已修改，等待下一次检测确认。'};}
  async pauseIfInstalled(){if(!this.value)return {ok:true,requested:false};try{await this.command('pause');return {ok:true,requested:true};}catch{return {ok:false,requested:true};}}
  diagnostics(){return this.call('mv6Diagnostics');}
}
module.exports={WindowsMv6Desktop};
