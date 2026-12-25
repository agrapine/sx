(function(){var id="match-42",title="Your \"move\"",body="Ana played\n</script>",data=[{"key":"page","value":"/match/\"42\""},{"key":"account","value":"ana"}],delay=1500;if(!('Notification' in window))return;
var notes=window.sxNotes||(window.sxNotes={shown:{},timers:{},tapped:[]});
var show=function(){delete notes.timers[id];if(notes.shown[id])notes.shown[id].close();notes.shown[id]=new Notification(title,{body:body,tag:id});
notes.shown[id].onclick=function(){window.focus();notes.tapped.push(data);};};
var go=function(){clearTimeout(notes.timers[id]);if(delay>0)notes.timers[id]=setTimeout(show,delay);else show();};
if(Notification.permission==='granted')go();
else if(Notification.permission==='default')Notification.requestPermission().then(function(p){if(p==='granted')go();});
})()

(function(){var id="match-42";var notes=window.sxNotes;if(!notes)return;
clearTimeout(notes.timers[id]);delete notes.timers[id];
if(notes.shown[id]){notes.shown[id].close();delete notes.shown[id];}
})()
