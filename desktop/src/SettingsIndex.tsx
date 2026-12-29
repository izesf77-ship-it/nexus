import {Icon} from './icons';
import type {ReactNode} from 'react';
import './settings-index.css';

type Tone='blue'|'cyan'|'orange'|'purple'|'coral'|'green'|'gray';
/** These tiles use the shared, licensed icon component; no custom vector paths. */
export function SettingsIconTile({name,tone}:{name:string;tone:Tone}){
 return <span className={`settings-icon-tile tone-${tone}`} aria-hidden="true"><Icon name={name} size={22}/></span>;
}
function Group({title,area,children}:{title:string;area:'account'|'appearance'|'notifications'|'security'|'about';children:ReactNode}){
 return <section className={`settings-index-group settings-index-${area}`} aria-label={title}><h2>{title}</h2><div className="settings-index-card">{children}</div></section>;
}
function Row({name,detail,icon,tone,onClick}:{name:string;detail:string;icon:string;tone:Tone;onClick:()=>void}){
 return <button type="button" className="settings-index-row" onClick={onClick}><SettingsIconTile name={icon} tone={tone}/><span className="settings-index-copy"><b>{name}</b><span>{detail}</span></span><Icon name="chevron" size={18}/></button>;
}
export function revealSettings(id:string){
 const target=document.getElementById(id);
 if(!target)return;
 target.scrollIntoView({block:'start',behavior:document.querySelector('.app.reduce-motion')||window.matchMedia('(prefers-reduced-motion: reduce)').matches?'instant':'smooth'});
 const heading=target.matches('h2,h3')?target:target.querySelector('h2,h3');
 if(heading instanceof HTMLElement){heading.tabIndex=-1;heading.focus({preventScroll:true});}
}
export function SettingsIndex({profileName,themeName,wallpaperName,hasEmail,hasRestrictions,hasRecovery,notifications,onProfile}:{profileName:string;themeName:string;wallpaperName:string;hasEmail:boolean;hasRestrictions:boolean;hasRecovery:boolean;notifications?:ReactNode;onProfile:()=>void}){
 const row=(name:string,detail:string,icon:string,tone:Tone,id:string)=><Row name={name} detail={detail} icon={icon} tone={tone} onClick={()=>revealSettings(id)}/>;
 return <div className={`settings-index${notifications?' has-notifications':''}`} aria-label="Разделы настроек">
  <Group title="Аккаунт" area="account">
   <Row name="Профиль" detail={profileName} icon="profile" tone="blue" onClick={onProfile}/>
   {hasEmail&&row('Email','Привязка и подтверждение','mail','cyan','settings-email')}
   {hasRestrictions&&row('Ограничения','Статус и лимиты аккаунта','shieldhalf','orange','settings-restrictions')}
  </Group>
  <Group title="Внешний вид" area="appearance">
   {row('Темы и оформление',themeName,'palette','purple','settings-themes')}
   {row('Фон чатов',wallpaperName,'images','cyan','settings-wallpapers')}
   {row('Размер текста и анимации','Локальные предпочтения','settings','purple','settings-display')}
   {row('Акцентный цвет','Палитра интерфейса','settings','purple','settings-accent')}
  </Group>
  {notifications&&<Group title="Уведомления" area="notifications">{notifications}</Group>}
  <Group title="Безопасность" area="security">
   {row('Защита данных','Ключи и сеанс','lock','green','settings-security')}
   {row('Конфиденциальность','Локальные данные и присутствие','shieldhalf','green','settings-privacy')}
   {row('Устройства','Активные сеансы','device','blue','settings-devices')}
   {hasRecovery&&row('Ключ восстановления','Управление доступом','key','orange','settings-recovery')}
   {notifications&&window.nexus?.screenLock&&row('Блокировка Nexus','PIN-код для этого компьютера','lock','purple','settings-pin')}
   {notifications&&row('Локальный кэш','Управление историей','archive','gray','settings-cache')}
  </Group>
  <Group title="Приложение" area="about">
   {row('Диагностика','Безопасный локальный снимок','info','gray','settings-diagnostics')}
   {row('Поддержка','Апелляции и помощь','mail','cyan','settings-support')}
   {row('О Nexus Desktop','Версия и сведения','info','gray','settings-about')}
  </Group>
 </div>;
}
