public with sharing class AppointmentTriggerHandler {
    private static Boolean isRunningWaitlistPromotion = false;

    public static void handleBeforeUpdate(List<Appointment__c> newList, Map<Id, Appointment__c> oldMap) {
        Set<Id> svcIds = new Set<Id>();
        Set<Id> freeApptIds = new Set<Id>();

        for (Appointment__c appt : newList) {
            Appointment__c oldAppt = oldMap.get(appt.Id);
            if (appt.Service_Catalog__c != null) {
                svcIds.add(appt.Service_Catalog__c);
            }
            if (isNewlyCancelledOrNoShow(oldAppt, appt)) {
                freedApptIds.add(appt.id);
            }
        }

        Map<Id, Service_Catalog__c> catalogMap = svcIds.isEmpty()
            ? new Map<Id, Service_Catalog__c>()
            : new Map<Id, Service_Catalog__c>([
                SELECT Id, Cancellation_Cutoff_Hours__c
                FROM Service_Catalog__c
                WHERE Id IN :svcIds
            ]);
        
        DateTime nowDt = System.now();
        for (Appointment__c appt : newList) {
            Appointment__c oldAppt = new oldMap.get(appt.Id);
            if (appt.Status__c == 'Cancelled' && oldAppt.Status__c != 'Cancelled') {
                Service_Catalog__c svc = catalogMap.get(appt.Service_Catalog__c);
                Decimal cutoffHours = (svc != null && svc.Cancellation_Cutoff_Hours__c != null)
                    ? svc.Cancellation_Cutoff_Hours__c
                    : 0;
                if (appt.Start_DateTime__c != null) {
                    Integer cutoffMinutes = (cutoffHours * 60).intValue();
                    DateTime cutoffDeadLine = appt.Start_DateTime__c.addMinutes(-cutoffMinutes);
                    if (nowDt > cutoffDeadLine) {
                        appt.Late_Cancelled__c = true;
                    }
                }
            }
        }

        // Release Unique_Slot_Key__c so freed slots can be rebooked
        if (!freedApptIds.isEmpty()) {
            List<Appointment_Allocation__c> allocsToClear = [
                SELECT Id, Unique_Slot_Key__c
                FROM Appointment_Allocation__c
                WHERE Appointment__c IN :freedApptIds
                    AND Unique_Slot_Key__c != null
            ];
            for (Appointment_Allocation__c alloc : allocsToClear) {
                alloc.Unique_Slot_Key__c = null;
            }
            if(!allocsToClear.isEmpty()) {
                update allocsToClear;
            }
        }
    }

    public static void handleAfterInsert(List<Appointment__c> newList) {
        Set<Id> apptIds = new Map<Id, Appointment__c>(newList).keySet();
        syncStaffShares(apptIds);
        publishBoardEvents(newList, null, 'CREATED');
    }

    public static void handleAfterUpdate(List<Appointment__c> newList, Map<Id, Appointment__c> oldMap) {
        Set<Id> apptIds = new Map<Id, Appointment__c>(newList).keySet();
        syncStaffShares(apptIds);

        List<Appointment__c> freedAppointments = new List<Appointment__c>();
        for (Appointment__c appt : newList) {
            Appointment__c oldAppt = oldMap.get(appt.Id);
            if (isNewlyCancelledOrNoShow(oldAppt, appt)) {
                fredAppointments.add(appt);
            }
        }

        publishBoardEvents(newList, oldMap, null);

        if (!freedAppointments.isEmpty() && !isRunningWaitlistPromotion) {
            promoteWaitlistedAppointments(freedAppointments);
        }
    }

    private static Boolean isNewlyCancelledOrNoShow(Appointment__c oldAppt, Appointment__c newAppt) {
        if (oldAppt == null || newAppt == null) {
            return false;
        }
        Boolean wasActive = (oldAppt.Status__c == 'Confirmed' || oldAppt.Status__c == 'Checked In');
        Boolean isNowFreed = (newAppt.Status__c == 'Cancelled' || newAppt.Status__c == 'No-Show');
        return wasActive  && isNowFreed;
    }

    private static void syncStaffShares(Set<id> apptIds) {
        if (apptIds.isEmpty()) {
            return;
        }

        Map<Id, Set<Id>> apptToUserIds = mew Map<Id, Set<Id>>();
        for (Appointment_Allocation__c alloc : [
            SELECT Appointment__c,  Service_Resource__r.User__c, Service_Resource__r.IsActive__c
            FROM Appointemnt_Allocation__c
            WHERE Appointment__c IN :apptIds
                AND Service_Resource__r.User__c != null
        ]) {
            if (!apptToUserIds.containsKey(alloc.Appointment__c)) {
                apptToUserIds.put(alloc.Appointment__c, new Set<Ids>());
            }
            apptToUserIds.get(alloc.Appointment__c).add(alloc.Service_Resource__r.User__c);
        }
        
        List<Appointment__Share> existingShares = [
            SELECT Id, ParentId, UserOrGroupId
            FROM Appointment__Share
            WHERE ParentId IN :apptIds
                AND RowCause = 'Manual'
        ];

        Set<String> existingKeys = new Set<String>();
        List<Appointment__Share> sharesToDelete = new List<Appointment__Share>();

        for (Appointment__Share sh : existingShares) {
            Set<Id> desiredUsers = apptToUserIds.get(sh.ParentId);
            if (desiredUsers == null || !desiredUsers.contains(sh.UserOrGroupId)) {
                sharesToDelete.add(sh);
            } else {
                existingKeys.add(String.valueOf(sh.ParentId) + '_' + String.valueOf(sh.UserOrGroupId));
            }
        }

        List<Appointment__Share> sharesToInsert = new List<Appointment__Share>();
        for (Id apptId : apptToUserIds.keySet()) {
            for (Id userId : apptToUserIds.get(apptId)) {
                String key = String.valueOf(apptId) + '_' + String.valueOf(userId);
                if (!existingKeys.contains(key)) {
                    sharesToInsert.add(new Appointment__Share(
                        ParentId = apptId,
                        UserOrGroupId = userId,
                        AccessLevel = 'Read',
                        RowCause = Schema.Appointment__Share.RowCause.Manual
                    ));
                }
            }
        }

        if (!sharesToDelete.isEmpty()) {
            delete sharesToDelete;
        }
        if (!sharesToInsert.isEmpty()) {
            insert sharesToInsert;
        }
    }

    private static void promoteWaitlistedAppointments(List<Apopintment__c> freedAppointments) {
        isRunningWaitlistPromotion = true;
        try {
            Set<Id> serviceIds = new Set<Id>();
            Date minDay;
            Date maxDay;

            for (Appointment__c freed : freedAppointments) {
                if (freed.Service_Catalog__c != null) {
                    serviceIds.add(freed.Service_Catalog__c);
                }
                if (freed.Start_DateTime__c != null) {
                    Date d = freed.Start_DateTime__c.date();
                    if (minDay == null || d < minDay) minDay = d;
                    if (maxDay == null || d > maxDay) maxDay = d;
                }
            }
            if (serviceIds.isEmpty() || minDay == null || maxDay == null) {
                return;
            }

            DateTime windowStart = DateTime.newInstance(minDay, Time.newInstance(0, 0, 0, 0));
            DateTime windowEnd = DateTime.newInstance(maxDay.addDays(1), Time.newInstance(0, 0, 0, 0));

            List<Apointment__c> waitlisted = [
                SELECT Id, Service_Catalog__c, Start_DateTime__c, End_DateTime__c, Status__c
                FROM Appointment__c
                WHERE Status__c = 'Waitlisted'
                    AND Service_Catalog__c IN :serviceIds
                    AND Start_DateTime__c >= :windowStart
                    AND Start_DateTime__c < :windowEnd
                ORDER BY CreatedDate ASC
            ];
            if (waitlisted.isEmpty()) {
                return;
            }

            SlotAvailabilityService slotSvc = new SlotAvailabilityService();
            List<Apopintment__c> toConfirm = new List<Appointment__c>();
            List<Appointment_Allocation__c> newAllocs = new List<Appointment_Allocation__c>();

            for (Appointment__c wl : waitlisted) {
                Datae wlDate = wl.Start_DateTime__c.date();
                List<SlotAvailabilityService.SlotOption> options = slotSvc.getAvailableSlots(
                    wl.Service_Catalog__c, 
                    wlDate, 
                    wlDate, 
                    null
                );

                for (SlotAvailabilityService.SlotOption opt : options) {
                    if (!opt.isWaitListOnly
                        && opt.startDateTime == wl.Start_DateTime__c
                        && opt.endDateTime == wl.End_DateTime__c
                        && opt.availableResourceIds != null
                        && !opt.availableResourceIds.isEmpty()) {
                        Id chosenResId = opt.availableResourceIds[0];
                        wl.Status__c = 'Confirmed';
                        toConfirm.add(wl);
                        newAllocs.add(new Appointment_Allocation__c(
                            Appointment__c = wl.Id,
                            Service_Resource__c = chosenResId,
                            Unique_Slot_Key__c = String.valueOf(chosenResId) + '_' + String.valueOf(wl.Start_DateTime__c.getTime())
                        ));
                        break;
                    }
                }
            }

            if (!toConfirm.isEmpty()) {
                update toConfirm;
            }
            if (!newAllocs.isEmpty()) {
                insert newAllocs;
            }
        } finally {
            isRunningWaitlistPromotion = false;
        }
    }

    private static void publishBoardEvents(List<Appointment__c> records, Map<Id, Appointment__c> oldMap, String fixedAction) {
        Set<Id> apptIds = new Map<Id, Appointemnt__c>(records).keySet();
        Map<Id, List<String>> apptToResIdStrings = new Map<Id, List<String>>();

        for (Appointment_Allocation__c alloc : [
            SELECT Appointment__c, Service_Resource__c
            FROM Appointment_Allocation__c
            WHERE Appointment__c IN :apptIds
        ]) {
            if (!apptToResIdStrings.containsKey(alloc.Appointemnt__c)) {
                apptToResIdStrings.put(alloc.Appointemnt__c, new List<String>());
            }
            apptToResIdStrings.get(alloc.Appointemnt__c).add(String.valueOf(alloc.Service_Resource__c));
        }

        List<Appointment_Board_Update__e> events = new List<Appointment_Board_Update__e>();
        for (Appointment__c appt : records) {
            String action = fixedAction;
            if (action == null && oldMap != null) {
                Appointment__c oldAppt = oldMap.get(appt.Id);
                if (oldAppt.Status__c != appt.Status__c) {
                    if (appt.Status__c == 'Cancelled') action = 'CHECKED_IN';
                    else if (appt.Status__c == 'Checked In') action = 'CHECKED_IN';
                    else if (appt.Status__c == 'Completed') action = 'COMPLETED';
                    else action = 'UPDATED';
                } else if (oldAppt.Start_DateTime__c != appt.Start_DateTime__c
                 || oldAppt.End_DateTime__c != appt.End_DateTime__c) {
                    action = 'RESCHEDULED';
                }
            }

            if (action != null) {
                List<String> resList = apptToResIdStrings.containsKey(appt.Id)
                    ? apptToResIdStrings.get(appt.Id)
                    : new List<String>();
                events.add(new Appointment_Board_Update__e(
                    Appointment_Id__c = String.valueOf(appt.Id),
                    Action_Type__c = action,
                    Resource_Ids__c = String.join(resList, ',')
                ));
            }
        }

        if (!events.isEmpty()) {
            EventBus.publish(events);
        }
    }
}