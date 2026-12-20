"use strict";

const initScreenEvents = ((() => {
    
    const connectedScreens = {};
    let connectedScreenCount = 0;

    let hasPowerEvents = false;

    return () => {

        Object.keys(connectedScreens).forEach(v => connectedScreens[v] = false)
        
        connectedScreenCount = 0;
        workspace.screens.forEach(function(output) {
            
            connectedScreenCount++;
            if (connectedScreens.hasOwnProperty(output.name))
                return;

            connectedScreens[output.name] = true;

            console.log(output.name);
            for(var property in output) {
                console.log(`${property} = ${output[property]}`);
            }

            // Does not work after version 6.6
            if (('wakeup' in output) && ('aboutToTurnOff' in output)) {
                hasPowerEvents = true;
                output.wakeUp.connect(function() {
                    callDBus("org.kde.kwin.ScreenPower", "/ScreenPower", "org.kde.kwin.ScreenPower", "wakeUp", output.name);
                });

                output.aboutToTurnOff.connect(function() {
                    callDBus("org.kde.kwin.ScreenPower", "/ScreenPower", "org.kde.kwin.ScreenPower", "aboutToTurnOff", output.name);
                });
            }
        });
        
        let prevCount = 0;
        Object.entries(connectedScreens).forEach(([k, v]) => {
            prevCount++;
            if (v === false) {
                delete connectedScreens[k];
            }
        });

        if ((hasPowerEvents == false)) {
            const event = connectedScreenCount > 0 ? "wakeup" : "aboutToTurnOff";
            const name = "Generic";
            callDBus("org.kde.kwin.ScreenPower", "/ScreenPower", "org.kde.kwin.ScreenPower", event, name);
        }
    };
})());

workspace.screensChanged.connect(initScreenEvents);
initScreenEvents();