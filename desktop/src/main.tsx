import {ScreenGate} from './ScreenGate';import React from 'react';import{createRoot}from'react-dom/client';import{App}from'./App';import'./styles.css';import'./winter-theme.css';import'./chat-list-layout.css';
createRoot(document.getElementById('root')!).render(<React.StrictMode><ScreenGate><App/></ScreenGate></React.StrictMode>);
