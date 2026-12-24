import {useState} from 'react';
import {revealSettings} from './SettingsIndex';
export function SupportPrivacyInfo({hasRestrictions,hasPresence}:{hasRestrictions:boolean;hasPresence:boolean}){
 const [notice,setNotice]=useState('');
 const address='support@zoomix-one.ru';
 return <>
 <section className="settings-card" id="settings-privacy"><h2>Конфиденциальность</h2>
  {hasPresence&&<button className="secondary wide" onClick={()=>revealSettings('settings-presence')}>Последняя активность и статус «В сети»</button>}
  <h3>Переписка</h3><p className="muted">В личных и групповых MLS-чатах поддерживаемые сообщения и вложения передаются в зашифрованном виде. Серверу могут быть доступны служебные данные: идентификаторы, время, публичные ключи устройств, адресаты и статусы доставки. Публичная лента Feed не является E2EE-перепиской.</p>
  <h3>На этом устройстве</h3><p className="muted">Ключи устройства и данные сеанса защищаются хранилищем ОС; кэш и частные настройки сохраняются локально. При недоступном защищённом хранилище вход блокируется. Удаление локальной истории не удаляет серверный аккаунт.</p>
  <h3>Вопросы данных</h3><p className="muted">По вопросам удаления аккаунта и данных обратитесь в службу поддержки. В клиенте нет отдельного подтверждённого API удаления аккаунта.</p>
 </section>
 <section className="settings-card" id="settings-support"><h2>Поддержка</h2>
  {hasRestrictions&&<button className="secondary wide" onClick={()=>revealSettings('settings-restrictions')}>Ограничения и апелляции</button>}
  <label>Адрес поддержки<input aria-label="Адрес поддержки Nexus" readOnly value={address}/></label>
  <button className="secondary wide" onClick={()=>void navigator.clipboard.writeText(address).then(()=>setNotice('Адрес скопирован')).catch(()=>setNotice('Скопируйте адрес вручную'))}>Скопировать адрес поддержки</button>
  {notice&&<p role="status">{notice}</p>}
  <p className="muted">Полноценные тикеты с перепиской и статусами не перенесены: серверный API не подтверждён. Приложение не отправляет обращение при копировании адреса.</p>
  <details><summary>Что делать, если потерял устройство?</summary><p className="muted">Выполните вход по ключу восстановления на новом устройстве. Не передавайте ключ поддержке. Восстановление аккаунта не гарантирует расшифровку прежних сообщений на новом устройстве.</p></details>
  {hasRestrictions&&<details><summary>Почему ограничили отправку?</summary><p className="muted">Причину и срок проверьте на действующем экране ограничений; там же отображается возможность подачи апелляции.</p></details>}
  <details><summary>Как сменить Email?</summary><p className="muted">Откройте настройки аккаунта → Email. Введённый новый адрес требует подтверждения.</p></details>
 </section>
 </>
}
