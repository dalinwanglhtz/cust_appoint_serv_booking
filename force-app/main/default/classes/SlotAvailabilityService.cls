public with sharing class SlotAvailabilityService {
    private static final Integer STEP_MINUTES = 30;

    public class SlotOption {
        @AuraEnabled public DateTime startDateTime;
        @AuraEnabled public DateTime endDateTime;
        @AuraEnabled public List<Id> availableResourceIds;
        @AuraEnabled public Boolean isWaitListOnly;
    }

    private class TimeInterval {
        DateTime startDt, endDt;
        TimeInterval(DateTime s, DateTime e) { startDt = s; endDt = e;}
    }

    public List<SlotOption> getAvailableSlots(Id serviceId, Date startDate, Date endDate, Id preferredResId) {
        List<SlotOption> slots = new List<SlotOption>();
        if (serviceId == null || startDate == null || endDate == null || endDate < startDate) {
            return slots;
        }

        List<Service_Catalog__c> catalogs = [
            SELECT Id, Duration_Minutes__c, Buffer_Minutes__c, Required_Skill__c, Active__c
            FROM Service_Catalog__c
            WHERE Id = :serviceId AND Active__c = true
            LIMIT 1
        ];
        if (catalogs.isEmpty()) {
            return slots;
        }

        Service_Catalog__c svc = catalogs[0];
        Integer duration = svc.Duration_Minutes__c != null ? svc.Duration_Minutes__c.intValue() : 30;
        Integer buffer = svc.Buffer_Minutes__c != null ? svc.Buffer_Minutes__c.intValue() : 0;

        List<Service_Resource__c> candidates = [
            SELECT Id, Skills__c
            FROM Service_Resource__c
            WHERE Active__c = TRUE
        ];

        Set<Id> eligibleResIds = new Set<Id>();
        for (Service_Resource__c res : candidates) {
            if (preferredResId != null &&  res.Id != preferredResId) {
                continue;
            }
            if (hasRequiredSkill(res.Skills__c,  svc.Required_Skill__c)) {
                eligibleResIds.add(res.Id);
            }
        }
        if (eligibleResIds.isEmpty()) {
            return slots;
        }

        Date queryStartDate = startDate.addDays(-1);
        Date queryEndDate = endDate.addDays(1);
        DateTime queryStartDt = DateTime.newInstance(queryStartDate, Time.newInstance(0, 0, 0, 0));
        DateTime queryEndDt = DateTime.newInstance(queryEndDate.addDays(1), Time.newInstance(0, 0, 0, 0));

        List<Availability_Rule__c> rules = [
            SELECT Service_Resource__c, Rule_Type__c, Day_Of_Week__c, Specific_Date__c, Start_Time__c, End_Time__c
            FROM Availability_Rule__c
            WHERE Service_Resource__c IN :eligibleResIds
                AND (
                    Rule_Type__c = 'Recurring'
                    OR (
                        Specific_Date__c >= :queryStartDate AND Specific_Date__c <= :queryEndDate
                    )
                )
        ];

        List<Appointment_Allocation__c> busyAllocs = new BusyReader().getBusy(eligibleResIds, queryStartDt, queryEndDt);

        Map<Id, Map<Date, List<TimeInterval>>> freeByResAndDay = buildFreeWindows(
            eligibleResIds, rules, busyAllocs, startDate, endDate
        );

        Date cursorDay = startDate;
        while (cursorDay <= endDate) {
            Boolean hasWorkingHoursOnDay = false;
            Map<Id, List<TimeInterval>> dayFreeMap = new Map<Id, List<TimeInterval>>();

            for (Id resId : eligibleResIds) {
                List<TimeInterval> resDayIntervals = freeByResAndDay.get(resId)?.get(cursorDay);
                if (resDayIntervals != null && !resDayIntervals.isEmpty()) {
                    hasWorkingHoursOnDay = true;
                    dayFreeMap.put(resId, resDayIntervals);
                }
            }

            DateTime slotCursor = DateTime.newInstance(cursorDay, Time.newInstance(0, 0, 0, 0));
            DateTime dayEnd = slotCursor.addDays(1);

            while (slotCursor.addMinutes(duration + buffer) <= dayEnd) {
                if (slotCursor > System.now()) {
                    DateTime slotEnd = slotCursor.addMinutes(duration);
                    DateTime requiredEnd = slotEnd.addMinutes(buffer);
                    List<Id> openRes = findResourcesCovering(dayFreeMap, slotCursor, requiredEnd);

                    if (!openRes.isEmpty()) {
                        slots.add(buildSlot(slotCursor, slotEnd, openRes, false));
                    } else if (hasWorkingHoursOnDay) {
                        slots.add(buildSlot(slotCursor, slotEnd, new List<Id>(), true));
                    }
                }
                slotCursor = slotCursor.addMinutes(STEP_MINUTES);
            }

            cursorDay = cursorDay.addDays(1);
        }

        return slots;
    }

    private static Boolean hasRequiredSkill(String resourceSkills, String requiredSkill) {
        if (String.isBlank(requiredSkill)) {
            return true;
        }
        if (String.isBlank(resourceSkills)) {
            return false;
        }
        Set<String> skillSet = new Set<String>(resourceSkills.split(';'));
        return skillSet.contains(requiredSkill);
    }

    private static Map<Id, Map<Date, List<TimeInterval>>> buildFreeWindows(
        Set<Id> resIds,
        List<Availability_Rule__c> rules,
        List<Appointment_Allocation__c> busyAllocs,
        Date startDate,
        Date endDate
    ) {
        Map<Id, Map<Date, List<TimeInterval>>> result = new Map<Id, Map<Date, List<TimeInteval>>>();
        for (Id resId : resIds) {
            result.put(resId, new Map<Date, List<TimeInterval>>());
        }

        Map<Id, List<Availability_Rule__c>> rulesByRes = new Map<Id, List<Availability_Rule__c>>();
        for (Availability_Rule__c r : rules) {
            if (!rulesByRes.containsKey(r.Service_Resource__c)) {
                rulesByRes.put(r.Service_Resource__c, new List<Availability_Rule__c>());
            }
            rulesByRes.get(r.Service_Resource__c).add(r);
        }

        Map<Id, List<TimeInterval>> busyByRes = new Map<Id, List<TimeInterval>>();
        for (Appointment_Allocation__c alloc : busyAllocs) {
            DateTime startDt = alloc.Appointment__r.Start_DateTime__c;
            DateTime endDt = alloc.Appointment__r.End_DateTime__c;
            Decimal bufDec = alloc.Appointment__r.Service_Catalog__r.Buffer_Minutes__c;
            Integer bufMins = bufDec != null ? bufDec.intValue() : 0;

            if (!busyByRes.containsKey(alloc.Service_Resource__c)) {
                busyByRes.put(alloc.Service_Resource__c, new List<TimeInteval>());
            }
            busyByRes.get(alloc.Service_Resource__c).add(new TimeInterval(startDt, endDt.addMinutes(bufMins)));
        }

        for (Id resId : resIds) {
            List<Availability_Rule__c> resRules = rulesByRes.containKey(resId)
                ? rulesByRes.get(resId)
                : new List<Availability_Rule__c>();
            List<TimeInterval> resBusy = busyByRes.containsKey(resId)
                ? busyByRes.get(resId)
                : new List<TimeInterval>();
            
            Date d = startDate;
            while (d <= endDate) {
                String dayCode = DateTime.newInstance(d, Time.newInstance(12, 0, 0, 0)).format('E').left(3);
                List<TimeInterval> recurringWins = new List<TimeInterval>();
                List<TimeInterval> overrideWins = new List<TimeInterval>();
                List<TimeInterval> blackouts = new List<TimeInterval>();

                for (Availability_Rule__c r : resRules) {
                    if (r.Start_Time__c == null || r.End_Time__c == null) {
                        continue;
                    }
                    if (r.Rule_Type__c == 'Recurring' && r.Day_Of_Week__c == dayCode) {
                        recurringWins.add(new TimeInterval(
                            DateTime.newInstance(d, r.Start_Time__c),
                            DateTime.newInstance(d, r.End_Time__c)
                        ));
                    } else if (r.Rule_Type__c == 'Override_Open' && r.Specific_Date__c == d) {
                        overrideWins.add(new TimeInterval(
                            DateTime.newInstance(d, r.Start_Time__c),
                            DateTime.newInstance(d, r.End_Time__c)
                        ));
                    } else if (r.Rule_Type__c == 'Blackout' && r.Specific_Date__c == d) {
                        blackouts.add(new TimeInterval(
                            DateTime.newInstance(d, r.Start_Time__c),
                            DateTime.newInstance(d, r.End_Time__c)
                        ));
                    }
                }

                List<TimeInterval> windows = !overrideWins.isEmpty() ? overrideWins : recurringWins;
                for (TimeInterval blk : blackouts) {
                    windows = subtractInterval(windows, blk);
                }
                for (TimeInterval busy : resBusy) {
                    windows = subtractInterval(windows, busy);
                }

                result.get(resId).put(d, windows);
                d = d.addDays(1);
            }
        }

        return result;
    }

    private static List<Id> findResourcesCovering(Map<Id, List<TimeInterval>> freeMap, DateTime reqStart, DateTime reqEnd) {
        List<Id> matched = new List<Id>();
        for (Id resId : freeMap.keySet()) {
            for (TimeInterval iv : freeMap.get(resId)) {
                if (iv.startDt <= reqStart && iv.endDt >= reqEnd) {
                    matched.add(resId);
                    break;
                }
            }
        }

        return matched;
    }

    private static SlotOption buildSlot(DateTime s, DateTime e, List<Id> resIds, Boolean waitlistOnly) {
        SlotOption opt = new SlotOption();
        opt.startDateTime = s;
        opt.endDateTime = e;
        opt.availableResourceIds = resIds;
        opt.isWaitListOnly = waitlistOnly;
        return opt;
    }

    private static List<TimeInterval> subtractInterval(List<TimeInterval> windows, TimeInterval busy) {
        List<TimeInterval> result = new List<TimeInterval>();
        for (TimeInterval w : windows) {
            if (busy.endDt <= w.startDt || busy.startDt >= w.endDt) {
                result.add(w);
            } else {
                if (busy.startDt > w.startDt) result.add(new TimeInterval(w.startDt, busy.startDt));
                if (busy.endDt < w.endDt) result.add(new TimeInterval(busy.endDt, w.endDt));
            }
        }

        return result;
    }

    private without sharing class BusyReader {
        List<Appointment_Allocation__c> getBusy(Set<Id> resIds, DateTime fromDt, DateTime toDt) {
            return [SELECT Id, Service_Resource__c, Appointment__r.Start_DateTime__c, Appointment__r.End_DateTime__c,
                        Appointment__r.Service_Catalog__r.Buffer_Minutes__c
                    FROM Appointment_Allocation__c
                    WHERE Service_Resource__c IN :resIds
                        AND Appointment__r.Status__c IN ('Confirmed', 'Checked In')
                        AND Appointment__r.Start_DateTime__c < :toDt
                        AND Appointment__r.End_DateTime__c >: fromDt
            ];
        }
    }
}